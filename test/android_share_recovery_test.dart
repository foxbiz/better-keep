import 'dart:async';
import 'dart:io';

import 'package:better_keep/l10n/app_localization_config.dart';
import 'package:better_keep/models/label.dart';
import 'package:better_keep/models/label_sync_track.dart';
import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/note_sync_track.dart';
import 'package:better_keep/services/file_system.dart';
import 'package:better_keep/services/intent_handler_service.dart';
import 'package:better_keep/services/shared_image_note_service.dart';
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
  late _AndroidStore store;
  late _Images images;
  late List<Note> opened;
  late SharedPreferences prefs;
  String? signedIn;
  const id = '0f0e8400-e29b-41d4-a716-446655440000';

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    initializeAccountFileStorage(prefs);
    await AppState.init(prefs: prefs);
    signedIn = null;
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await Note.createTable(db);
    await NoteSyncTrack.createTable(db);
    await Label.createTable(db);
    await LabelSyncTrack.createTable(db);
    AppState.db = db;
    store = _AndroidStore()..install();
    images = _Images();
    opened = [];
  });
  tearDown(() async {
    store.uninstall();
    await db.close();
    debugDefaultTargetPlatformOverride = null;
  });

  // Each process has its own handler. Only the database and store survive.
  IntentHandlerService process() => IntentHandlerService(
    sharingIntent: _NoIntent(),
    imageNotes: images,
    openImageNote: opened.add,
    signedInUid: () => signedIn,
  );

  SharedMediaFile text(String value) => SharedMediaFile(
    path: value,
    type: SharedMediaType.text,
    mimeType: 'text/plain',
    message: id,
  );
  SharedMediaFile image() => SharedMediaFile(
    path: '/shares/$id/0/one.png',
    type: SharedMediaType.image,
    message: id,
  );

  Future<List<Object?>> contents() async =>
      (await db.query('note'))
          .map((row) => (row['plain_text'] as String).trim())
          .toList();

  for (final (name, share) in [('text', text), ('image', (_) => image())]) {
    test('$name is completed only after its note is stored', () async {
      store.add(id);
      var storedAtCompletion = 0;
      store.onComplete = () async {
        storedAtCompletion = (await db.query('note')).length;
      };
      await process().handleSharedFiles([share('words')]);
      expect(storedAtCompletion, 1);
      expect(store.calls, ['begin', 'complete']);
      expect((await Note.findBySyncId(id))?.syncId, id);
    });

    test('$name is not duplicated by death before completion', () async {
      store.add(id);
      final dead = Completer<void>();
      final reached = Completer<void>();
      store.onComplete = () {
        reached.complete();
        return dead.future;
      };
      unawaited(process().handleSharedFiles([share('words')]));
      await reached.future;
      expect(await db.query('note'), hasLength(1));

      store.onComplete = null;
      opened.clear();
      await process().handleSharedFiles([share('words')]);
      expect(await db.query('note'), hasLength(1));
      expect(store.shares, isEmpty);
      expect(opened, isEmpty);
    });

    test('$name is imported after death before its note is stored', () async {
      store.add(id);
      final reached = Completer<void>();
      store.onBegin = () {
        reached.complete();
        return Completer<void>().future;
      };
      unawaited(process().handleSharedFiles([share('words')]));
      await reached.future;
      expect(await db.query('note'), isEmpty);

      store.onBegin = null;
      await process().handleSharedFiles([share('words')]);
      expect(await db.query('note'), hasLength(1));
      expect(store.shares, isEmpty);
    });

    test('$name stays available after a failed save', () async {
      store.add(id);
      await db.execute(
        "CREATE TRIGGER full BEFORE INSERT ON note "
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
      final handler = process();
      await handler.handleSharedFiles([share('words')]);
      expect(store.calls, ['begin', 'retry']);
      expect(store.shares, contains(id));

      await db.execute('DROP TRIGGER full');
      await handler.handleSharedFiles([share('words')]);
      expect(await db.query('note'), hasLength(1));
      expect(store.shares, isEmpty);
    });

    test('$name that keeps failing is given up after three attempts', () async {
      store.add(id);
      await db.execute(
        "CREATE TRIGGER full BEFORE INSERT ON note "
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
      for (var i = 0; i < 3; i++) {
        expect(store.shares, contains(id));
        await process().handleSharedFiles([share('words')]);
      }
      expect(store.shares, isEmpty);
    });
  }

  test('a share delivered twice at once makes one note', () async {
    store.add(id);
    await Future.wait([
      process().handleSharedFiles([text('words')]),
      process().handleSharedFiles([text('words')]),
    ]);
    expect(await contents(), ['words']);
    expect(store.calls, isNot(contains('retry')));
    expect(store.shares, isEmpty);
  });

  test('a finished share is not imported even if its note is gone', () async {
    store.add(id);
    await process().handleSharedFiles([text('words')]);
    await db.delete('note');
    await process().handleSharedFiles([text('words')]);
    expect(await db.query('note'), isEmpty);
  });

  test('an invalid image is finished at once, a missing one is not', () async {
    store.add(id);
    images.error = const FormatException('Image exceeds 50 MB');
    await process().handleSharedFiles([image()]);
    expect(store.calls, ['begin', 'complete']);

    store
      ..all.clear()
      ..add(id);
    images.error = const FileSystemException('unavailable');
    await process().handleSharedFiles([image()]);
    expect(store.calls, ['begin', 'retry']);
  });

  Future<void> library(String generation, String? uid) async {
    await prefs.setString('account_files.live.active', generation);
    await prefs.setString('account_files.live.active.backup', generation);
    if (uid == null) {
      await prefs.remove('user_uid');
    } else {
      await prefs.setString('user_uid', uid);
    }
  }

  const libraryA = '11111111-1111-4111-8111-111111111111';
  const libraryB = '22222222-2222-4222-8222-222222222222';

  test('the open library is named before any share is begun', () async {
    await library(libraryA, 'a');
    store.add(id);
    await process().handleSharedFiles([text('words')]);
    expect(store.named, [
      {'library': 'live/$libraryA', 'account': 'live/a'},
    ]);
    expect(store.all, ['owner', 'begin', 'complete']);
  });

  test('an ambiguous library is never named', () async {
    await library(libraryA, 'a');
    await prefs.setString('account_files.live.active', libraryB);
    store.add(id);
    await process().handleSharedFiles([text('words')]);
    expect(store.named, isEmpty);
    expect(store.calls, ['retry']);
    expect(store.shares, {id: 0});
  });

  test('a share held for another account is left alone', () async {
    store
      ..add(id)
      ..held.add(id);
    await process().handleSharedFiles([text('words')]);
    expect(store.calls, ['begin']);
    expect(store.shares, {id: 0});
    expect(await db.query('note'), isEmpty);
  });

  test('a share waits while another account covers its library', () async {
    await library(libraryA, 'a');
    signedIn = 'b';
    store.add(id);
    await process().handleSharedFiles([image()]);
    expect(store.calls, ['retry']);
    expect(opened, isEmpty);
    signedIn = 'a';
    await process().handleSharedFiles([image()]);
    expect(opened, hasLength(1));
  });

  test('sign-out waits for the current import and keeps its share', () async {
    await library(libraryA, 'a');
    store.add(id);
    final reached = Completer<void>();
    final release = Completer<void>();
    store.onBegin = () {
      reached.complete();
      return release.future;
    };
    final handler = process();
    final importing = handler.handleSharedFiles([text('first')]);
    await reached.future;
    var paused = false;
    final pause = handler.pauseForSignOut().then((_) => paused = true);
    await pumpEventQueue();
    expect(paused, isFalse);

    store.onBegin = null;
    const next = '1f0e8400-e29b-41d4-a716-446655440000';
    store.add(next);
    final later = handler.handleSharedFiles([
      SharedMediaFile(
        path: 'second',
        type: SharedMediaType.text,
        message: next,
      ),
    ]);
    release.complete();
    await importing;
    await pause;
    expect(store.all, ['owner', 'begin', 'seal', 'interrupt']);
    expect(store.shares, containsPair(id, 0));

    // The old library is replaced before anything else may be imported.
    await pumpEventQueue();
    expect(store.calls.where((call) => call == 'begin'), hasLength(1));
    await db.delete('note');
    await library(libraryB, null);
    handler.resumeAfterSignOut();
    await later;
    expect(store.named.last, {'library': 'live/$libraryB', 'account': null});
    expect(await contents(), ['second']);
    expect(store.shares.keys, [id]);

    // If sign-out failed instead, the saved note is found by the share id.
    await library(libraryA, 'a');
    await process().handleSharedFiles([text('first')]);
    await process().handleSharedFiles([text('first')]);
    expect(await contents(), ['second', 'first']);
  });

  test('an image imported during sign-out is not opened', () async {
    await library(libraryA, 'a');
    store.add(id);
    final reached = Completer<void>();
    final release = Completer<void>();
    store.onBegin = () {
      reached.complete();
      return release.future;
    };
    final handler = process();
    final importing = handler.handleSharedFiles([image()]);
    await reached.future;
    final pause = handler.pauseForSignOut();
    release.complete();
    await importing;
    await pause;
    expect(opened, isEmpty);
    expect(store.shares, contains(id));
  });

  test('sign-out stops an image import instead of waiting for it', () async {
    await library(libraryA, 'a');
    store.add(id);
    final reached = Completer<void>();
    final release = Completer<void>();
    images.beforeSave = () {
      reached.complete();
      return release.future;
    };
    final handler = process();
    final importing = handler.handleSharedFiles([image()]);
    await reached.future;
    final pause = handler.pauseForSignOut();
    release.complete();
    await importing;
    await pause;
    expect(await db.query('note'), isEmpty);
    expect(opened, isEmpty);
    expect(store.all, ['owner', 'begin', 'seal', 'interrupt']);
    expect(store.shares, containsPair(id, 0));
  });

  testWidgets('only the user can claim shares without a known owner', (
    tester,
  ) async {
    final handler = process();
    addTearDown(handler.dispose);
    await library(libraryA, 'a');
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: AppState.navigatorKey,
        localizationsDelegates: betterKeepLocalizationDelegates,
        supportedLocales: betterKeepSupportedLocales,
        home: const Scaffold(),
      ),
    );
    Future<void> check() async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      handler.init();
      await handler.checkPendingIntents();
      debugDefaultTargetPlatformOverride = null;
      await tester.pumpAndSettle();
    }

    store.unowned.addAll(['x', 'y']);
    await check();
    expect(find.byType(AlertDialog), findsNothing, reason: 'signed out');

    signedIn = 'a';
    await check();
    expect(find.textContaining('2 earlier shares'), findsOneWidget);
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    await check();
    expect(find.byType(AlertDialog), findsNothing);
    expect(store.adopted, isEmpty);
    expect(store.all, isNot(contains('complete')));

    store.unowned.add('z');
    await check();
    expect(find.textContaining('1 earlier share '), findsOneWidget);
    await library(libraryB, 'b');
    signedIn = 'b';
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    debugDefaultTargetPlatformOverride = null;
    expect(store.adopted, isEmpty, reason: 'the account changed meanwhile');

    // The earlier Add never happened, so this account is asked about it too.
    store.unowned.add('w');
    await check();
    expect(find.textContaining('2 earlier shares'), findsOneWidget);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    debugDefaultTargetPlatformOverride = null;
    expect(store.adopted, ['z', 'w']);
  });

  testWidgets('a share that crashed every import is reported and dropped', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await tester.pumpWidget(
      MaterialApp(
        scaffoldMessengerKey: AppState.scaffoldMessengerKey,
        localizationsDelegates: betterKeepLocalizationDelegates,
        supportedLocales: betterKeepSupportedLocales,
        home: const Scaffold(),
      ),
    );
    store.add(id, attempts: 3);
    await process().handleSharedFiles([image()]);
    expect(images.calls, 0);
    expect(store.shares, isEmpty);
    await tester.pump();
    expect(
      find.text('This file could not be opened. Please try again.'),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    debugDefaultTargetPlatformOverride = null;
  });
}

class _AndroidStore {
  static const channel = MethodChannel('receive_sharing_intent/messages');
  final shares = <String, int>{};
  final all = <String>[];
  Iterable<String> get calls => all.where(
    (call) => const ['begin', 'complete', 'retry', 'interrupt'].contains(call),
  );
  final named = <Map<Object?, Object?>>[];
  final held = <String>{};
  final unowned = <String>[];
  final adopted = <Object?>[];
  Future<void> Function()? onBegin;
  Future<void> Function()? onComplete;

  void add(String id, {int attempts = 0}) => shares[id] = attempts;

  void install() => TestDefaultBinaryMessengerBinding
      .instance
      .defaultBinaryMessenger
      .setMockMethodCallHandler(channel, (call) async {
        all.add(call.method);
        switch (call.method) {
          case 'owner':
            named.add(call.arguments as Map);
            return null;
          case 'seal':
            return null;
          case 'unowned':
            return unowned;
          case 'adopt':
            adopted.addAll(call.arguments as List);
            return null;
        }
        final id = call.arguments as String;
        switch (call.method) {
          case 'begin':
            if (!shares.containsKey(id)) return null;
            if (held.contains(id)) return 0;
            shares[id] = shares[id]! + 1;
            await onBegin?.call();
            return shares[id];
          case 'complete':
            await onComplete?.call();
            shares.remove(id);
          case 'interrupt':
            shares[id] = shares[id]! - 1;
        }
        return null;
      });

  void uninstall() => TestDefaultBinaryMessengerBinding
      .instance
      .defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null);
}

class _NoIntent extends ReceiveSharingIntent {
  @override
  Stream<List<SharedMediaFile>> getMediaStream() => const Stream.empty();
  @override
  Future<List<SharedMediaFile>> getInitialMedia() async => [];
}

class _Images extends SharedImageNoteService {
  int calls = 0;
  Object? error;
  Future<void> Function()? beforeSave;

  @override
  Future<Note> create(
    List<SharedMediaFile> images, {
    String? shareId,
    bool Function()? isCancelled,
  }) async {
    calls++;
    if (error case final error?) {
      throw SharedImageImportException(images.first.path, error);
    }
    await beforeSave?.call();
    if (isCancelled?.call() ?? false) throw const SharedImageImportCancelled();
    final note = Note(syncId: shareId, title: 'image', content: '');
    if (await note.save() < 0) throw StateError('not saved');
    return note;
  }
}
