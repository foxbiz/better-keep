import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

import 'whisper_types.dart';

// Git LFS sizes and SHA-256 from https://huggingface.co/ggerganov/whisper.cpp/tree/main
// Approximate UI sizes cannot distinguish interrupted downloads.
const _models = {
  WhisperModelSize.tiny: (
    77691713,
    'be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21',
  ),
  WhisperModelSize.base: (
    147951465,
    '60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe',
  ),
  WhisperModelSize.small: (
    487601967,
    '1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b',
  ),
  WhisperModelSize.medium: (
    1533763059,
    '6c14d5adee5f86394037b4e4e8b59f1673b6cee10e3cf0b11bbdbee79c156208',
  ),
  WhisperModelSize.largeV1: (
    3094623691,
    '7d99f41a10525d0206bddadd86760181fa920438b6b33237e3118ff6c83bb53d',
  ),
  WhisperModelSize.largeV2: (
    3094623691,
    '9a423fe4d40c82774b6af34115b8b935f34152246eb19e80e376071d3f999487',
  ),
};

class WhisperModelFile {
  WhisperModelFile(this.file, this.length, this.digest);

  factory WhisperModelFile.forModel(File file, WhisperModelSize size) {
    final (length, digest) = _models[size]!;
    return WhisperModelFile(file, length, digest);
  }

  // A silent connection would otherwise block every queued model operation.
  static const stallTimeout = Duration(seconds: 60);

  final File file;
  final int length;
  final String digest;
  (DateTime, DateTime)? _verified;

  File get _partial => File('${file.path}.part');

  static final _cleanups = <String, Future<void>>{};

  // A download interrupted by process death leaves its partial file behind.
  // Cleanup runs once per path, and save waits for it before opening the file,
  // so it can never delete a download started by this process.
  Future<void> discardPartial() => _cleanups[file.path] ??= _deletePartial();

  Future<void> _deletePartial() async {
    try {
      if (await _partial.exists()) await _partial.delete();
    } on FileSystemException {
      // The next download overwrites it.
    }
  }

  Future<bool> _matches(File source) async {
    if (await source.length() != length) return false;
    final hash = await Isolate.run(
      () async => (await sha256.bind(source.openRead()).single).toString(),
    );
    return hash == digest;
  }

  // Recheck legacy files once per process and whenever the file changes.
  Future<bool> isValid() async {
    try {
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file || stat.size != length) {
        return false;
      }
      final stamp = (stat.modified, stat.changed);
      if (_verified == stamp) return true;
      if (!await _matches(file)) return false;
      _verified = stamp;
      return true;
    } on FileSystemException {
      return false;
    }
  }

  Future<void> save(
    Stream<List<int>> bytes,
    void Function(int, int)? onProgress, {
    Duration stallTimeout = stallTimeout,
  }) async {
    await discardPartial();
    final partial = _partial;
    try {
      var received = 0;
      final sink = await partial.open(mode: FileMode.write);
      try {
        await for (final chunk in bytes.timeout(stallTimeout)) {
          received += chunk.length;
          if (received > length) {
            throw const FormatException('Oversized model');
          }
          await sink.writeFrom(chunk);
          onProgress?.call(received, length);
        }
      } finally {
        await sink.close();
      }
      if (!await _matches(partial)) {
        throw const FormatException('Invalid model');
      }
      await partial.rename(file.path);
      final stat = await file.stat();
      _verified = (stat.modified, stat.changed);
    } finally {
      if (await partial.exists()) await partial.delete();
    }
  }
}
