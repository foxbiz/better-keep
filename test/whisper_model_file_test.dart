import 'dart:async';
import 'dart:io';

import 'package:better_keep/services/whisper/whisper_model_file.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory directory;
  late File file;
  late WhisperModelFile model;
  const bytes = [1, 2, 3, 4];

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('whisper_test');
    file = File('${directory.path}/model.bin');
    model = WhisperModelFile(
      file,
      bytes.length,
      sha256.convert(bytes).toString(),
    );
  });
  tearDown(() => directory.delete(recursive: true));

  test(
    'rejects incomplete and corrupt legacy models and rechecks a changed file',
    () async {
      await file.writeAsBytes([1]);
      expect(await model.isValid(), isFalse);
      await file.writeAsBytes(bytes);
      expect(await model.isValid(), isTrue);
      await file.writeAsBytes([4, 3, 2, 1]);
      await file.setLastModified(DateTime.utc(2020));
      expect(await model.isValid(), isFalse);
    },
  );

  test('discards only a partial download left by an earlier process', () async {
    await file.writeAsBytes(bytes);
    final partial = File('${file.path}.part');
    await partial.writeAsBytes([1]);
    await model.discardPartial();
    expect(await partial.exists(), isFalse);
    expect(await model.isValid(), isTrue);
    await model.discardPartial();
  });

  test('a download waits for a cleanup suspended before its delete', () async {
    final partial = _GatedFile(File('${file.path}.part'));
    await partial.inner.writeAsBytes([9]);
    await IOOverrides.runZoned(() async {
      final status = WhisperModelFile(file, model.length, model.digest);
      final cleanup = status.discardPartial();
      await partial.deleting.future;

      final saving = model.save(Stream.value(bytes), null);
      await pumpEventQueue();
      final openedEarly = partial.opened;
      partial.allowDelete.complete();
      await cleanup;
      await saving;

      expect(openedEarly, isFalse);
      expect(await model.isValid(), isTrue);
    }, createFile: (path) => partial.matches(path));
  });

  test('a cleanup requested during a download leaves its file alone', () async {
    final source = StreamController<List<int>>();
    final received = Completer<void>();
    final saving = model.save(source.stream, (count, _) => received.complete());
    source.add(bytes);
    await received.future;

    await model.discardPartial();
    await WhisperModelFile(file, model.length, model.digest).discardPartial();
    expect(await File('${file.path}.part').exists(), isTrue);

    await source.close();
    await saving;
    expect(await model.isValid(), isTrue);
  });

  test(
    'a silent download fails and leaves the previous model usable',
    () async {
      await file.writeAsBytes(bytes);
      final silent = StreamController<List<int>>();
      silent.add([1, 2]);
      await expectLater(
        model.save(
          silent.stream,
          null,
          stallTimeout: const Duration(milliseconds: 50),
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(silent.hasListener, isFalse);
      expect(await directory.list().length, 1);
      expect(await model.isValid(), isTrue);
      await silent.close();
    },
  );

  test(
    'only publishes verified bytes, including after a failed transfer',
    () async {
      Stream<List<int>> interrupted() async* {
        yield [1, 2];
        throw const HttpException('interrupted');
      }

      await expectLater(
        model.save(interrupted(), null),
        throwsA(isA<HttpException>()),
      );
      expect(await directory.list().toList(), isEmpty);

      await model.save(Stream.value(bytes), (received, total) {
        expect(file.existsSync(), isFalse);
        expect(received, total);
      });
      expect(await model.isValid(), isTrue);
      for (final bad in [
        [1],
        [1, 2, 3, 5],
        [1, 2, 3, 4, 5],
      ]) {
        await expectLater(
          model.save(Stream.value(bad), null),
          throwsFormatException,
        );
        expect(await file.readAsBytes(), bytes);
        expect(await directory.list().length, 1);
      }
    },
  );
}

class _GatedFile implements File {
  _GatedFile(this.inner);

  final File inner;
  final deleting = Completer<void>();
  final allowDelete = Completer<void>();
  bool opened = false;

  File matches(String path) => path == inner.path && !allowDelete.isCompleted
      ? this
      : Zone.root.run(() => File(path));

  @override
  String get path => inner.path;

  @override
  Future<bool> exists() => inner.exists();

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) {
    opened = true;
    return inner.open(mode: mode);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    if (!deleting.isCompleted) deleting.complete();
    await allowDelete.future;
    return inner.delete(recursive: recursive);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
