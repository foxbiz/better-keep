import 'dart:convert';
import 'dart:io';

import 'package:better_keep/components/universal_image.dart';
import 'package:better_keep/l10n/app_localizations.dart';
import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/note_attachment.dart';
import 'package:better_keep/models/note_sync_track.dart';
import 'package:better_keep/models/sketch.dart';
import 'package:better_keep/pages/sketch_page.dart';
import 'package:better_keep/services/external_sync/sync_mutation_journal.dart';
import 'package:better_keep/services/sketch_renderer.dart';
import 'package:better_keep/state.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  testWidgets('a drawing changed elsewhere while open is kept, a moved one '
      'is not copied', (tester) async {
    late Directory directory;
    late Database db;
    final compression = FlutterImageCompressPlatform.instance;
    FlutterImageCompressPlatform.instance = _SamePreview();
    await tester.runAsync(() async {
      directory = await Directory.systemTemp.createTemp('sketch-fork-');
      SharedPreferences.setMockInitialValues({});
      await AppState.init(prefs: await SharedPreferences.getInstance());
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await Note.createTable(db);
      await NoteSyncTrack.createTable(db);
      await SyncMutationJournal.install(db);
      AppState.db = db;
    });
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => directory.path,
    );
    var saves = 0;
    Note.syncTriggerOverride = () => saves++;
    addTearDown(() async {
      Note.syncTriggerOverride = null;
      FlutterImageCompressPlatform.instance = compression;
      UniversalImageCache.instance.clear();
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        null,
      );
      await db.close();
      await directory.delete(recursive: true);
    });
    final originalPath = '${directory.path}/original.json';
    final remotePath = '${directory.path}/remote.json';
    final movedPath = '${directory.path}/moved.json';
    final previewPath = '${directory.path}/preview.png';
    SketchStroke stroke(String points) =>
        SketchStroke(points: points, color: Colors.black, size: 5);
    late SketchData sketch;
    late Note note;
    await tester.runAsync(() async {
      sketch = SketchData(
        strokes: [stroke('100,100,0.5;200,200,0.5;')],
        strokesFilePath: originalPath,
        previewImage: previewPath,
        aspectRatio: kSketchA4Size.aspectRatio,
        strokesHydrated: true,
      );
      note = Note(
        title: 'Sketch',
        attachments: [NoteAttachment.sketch(sketch)],
      );
      await File(originalPath)
          .writeAsString(jsonEncode(sketch.toStrokesFileJson()));
      await File(previewPath).writeAsBytes(_SamePreview.bytes);
      await note.save();
    });
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: SketchPage(note: note, sketch: sketch),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> drawAndSave(int expectedSaves) async {
      await tester.drag(find.byType(InteractiveViewer), const Offset(80, 60));
      await tester.pump(const Duration(seconds: 4));
      for (var i = 0; i < 200 && saves < expectedSaves; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(saves, expectedSaves);
    }

    await tester.runAsync(() => File(originalPath).copy(movedPath));
    sketch.assignFrom(
      SketchData(
        strokes: sketch.strokes,
        strokesFilePath: movedPath,
        previewImage: previewPath,
        aspectRatio: kSketchA4Size.aspectRatio,
        strokesHydrated: true,
      ),
    );
    Future<void> tryLeaving() async {
      await tester.binding.handlePopRoute();
      for (var i = 0; i < 200 && find.text('Discard').evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('Discard'), findsOneWidget);
      await tester.pumpAndSettle();
    }

    await tester.runAsync(
      () => db.execute(
        "CREATE TRIGGER fail_save BEFORE UPDATE ON note BEGIN SELECT RAISE(ABORT, 'failed sketch'); END",
      ),
    );
    await tester.drag(find.byType(InteractiveViewer), const Offset(80, 60));
    await tryLeaving();
    expect(note.sketches, hasLength(1));
    expect(sketch.strokesFilePath, movedPath);
    expect(sketch.previewImage, previewPath);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => db.execute('DROP TRIGGER fail_save'));
    await drawAndSave(2);
    expect(note.sketches, hasLength(1));
    expect(sketch.strokes, hasLength(3));
    expect(sketch.strokesFilePath, isNot(anyOf(originalPath, movedPath)));

    final remoteStrokes = [stroke('300,300,0.5;400,400,0.5;')];
    final remote = SketchData(
      strokes: remoteStrokes,
      strokesFilePath: remotePath,
      previewImage: previewPath,
      aspectRatio: kSketchA4Size.aspectRatio,
      strokesHydrated: true,
    );
    await tester.runAsync(
      () =>
          File(remotePath)
              .writeAsString(jsonEncode(remote.toStrokesFileJson())),
    );
    await tester.drag(find.byType(InteractiveViewer), const Offset(80, 60));
    sketch.assignFrom(remote);
    await drawAndSave(3);
    expect(note.sketches, hasLength(2));
    expect(identical(note.sketches.first, sketch), isTrue);
    expect(sketch.strokesFilePath, remotePath);
    expect(sketch.strokes, remoteStrokes);
    final fork = note.sketches.last;
    expect(fork.strokesFilePath, isNot(anyOf(originalPath, remotePath)));
    expect(fork.strokes, hasLength(5));
    expect(fork.previewImage, isNot(previewPath));
    expect(sketch.previewImage, previewPath);
    final stored = await tester.runAsync(() => db.query('note'));
    expect(stored!.single['attachments'], contains(fork.strokesFilePath));
    await tester.runAsync(
      () => db.update('note', {'locked': 1, 'content': 'remote'}),
    );
    await tester.drag(find.byType(InteractiveViewer), const Offset(80, 60));
    await tryLeaving();
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(find.byType(SketchPage), findsNothing);
    expect(
      (await tester.runAsync(() => db.query('note')))!.single['content'],
      'remote',
    );
    await tester.pumpWidget(const SizedBox());
  });
}

class _SamePreview extends FlutterImageCompressPlatform {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
  static final bytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
  );
  @override
  Future<Uint8List> compressWithList(
    Uint8List image, {
    int minWidth = 1920,
    int minHeight = 1080,
    int quality = 95,
    int rotate = 0,
    int inSampleSize = 1,
    bool autoCorrectionAngle = true,
    CompressFormat format = CompressFormat.jpeg,
    bool keepExif = false,
  }) async => bytes;
}
