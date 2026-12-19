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

  testWidgets('a forked image sketch owns its background', (tester) async {
    late Directory directory;
    late Database db;
    final compression = FlutterImageCompressPlatform.instance;
    FlutterImageCompressPlatform.instance = _SamePreview();
    await tester.runAsync(() async {
      directory = await Directory.systemTemp.createTemp('sketch-fork-bg-');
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
    final previewPath = '${directory.path}/preview.png';
    final backgroundPath = '${directory.path}/photo.png';
    SketchStroke stroke(String points) =>
        SketchStroke(points: points, color: Colors.black, size: 5);
    late SketchData sketch;
    late Note note;
    await tester.runAsync(() async {
      sketch = SketchData(
        strokes: [stroke('100,100,0.5;200,200,0.5;')],
        strokesFilePath: originalPath,
        previewImage: previewPath,
        backgroundImage: backgroundPath,
        aspectRatio: kSketchA4Size.aspectRatio,
        strokesHydrated: true,
      );
      note = Note(
        title: 'Photo sketch',
        attachments: [NoteAttachment.sketch(sketch)],
      );
      await File(originalPath)
          .writeAsString(jsonEncode(sketch.toStrokesFileJson()));
      await File(previewPath).writeAsBytes(_SamePreview.bytes);
      await File(backgroundPath).writeAsBytes(_SamePreview.bytes);
      await note.save();
    });
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: SketchPage(note: note, sketch: sketch),
      ),
    );
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    final remote = SketchData(
      strokes: [stroke('300,300,0.5;400,400,0.5;')],
      strokesFilePath: remotePath,
      previewImage: previewPath,
      backgroundImage: backgroundPath,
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
    sketch.backgroundImage = '$backgroundPath.missing';
    await tester.pump(const Duration(seconds: 4));
    await tester.binding.handlePopRoute();
    for (var i = 0; i < 200 && find.text('Discard').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(saves, 1);
    expect(note.sketches, hasLength(1));
    expect(find.text('Discard'), findsOneWidget);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    sketch.backgroundImage = backgroundPath;
    await tester.drag(find.byType(InteractiveViewer), const Offset(80, 60));
    await tester.pump(const Duration(seconds: 4));
    for (var i = 0; i < 200 && saves < 2; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(saves, 2);
    expect(note.sketches, hasLength(2));
    final fork = note.sketches.last;
    expect(fork.backgroundImage, isNotNull);
    expect(fork.backgroundImage, isNot(backgroundPath));
    expect(sketch.backgroundImage, backgroundPath);
    await tester.runAsync(() async {
      expect(
        await File(fork.backgroundImage!).readAsBytes(),
        _SamePreview.bytes,
      );
      expect(await File(backgroundPath).readAsBytes(), _SamePreview.bytes);
    });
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
