import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/note_attachment.dart';
import 'package:better_keep/services/file_system.dart';
import 'package:better_keep/utils/file_utils.dart';
import 'package:better_keep/utils/logger.dart';
import 'package:path/path.dart' as path;
import 'package:uuid/uuid.dart';

/// Note-level operations that must behave identically across editor routes.
abstract final class NoteEditorActionService {
  /// Awaited before [copyAttachments] copies anything, so tests can hold a
  /// recovery while it is copying.
  static Future<void> Function()? beforeCopyOverride;

  static Future<Note> duplicate(Note source) async {
    final duplicate = Note(
      title: source.title,
      content: source.content,
      plainText: source.plainText,
      labels: source.labels,
      color: source.color,
      pinned: source.pinned,
      archived: source.archived,
      locked: false,
      readOnly: source.readOnly,
      attachments: source.attachments
          .map((attachment) => NoteAttachment.fromJson(attachment.toJson()))
          .toList(),
    );
    final password = source.password;
    if (source.locked) {
      if (password == null || password.isEmpty) {
        throw const NoteLockException(
          'A locked note must be unlocked before it can be duplicated',
        );
      }
      await duplicate.lock(password);
    } else if (await duplicate.save() < 0) {
      throw StateError('The duplicate note could not be saved');
    }
    return duplicate;
  }

  /// Deletes the files [copyAttachments] made for [copies] of [originals],
  /// when the note they were for could not be saved.
  static Future<void> discardCopiedFiles(
    List<NoteAttachment> originals,
    List<NoteAttachment> copies,
  ) async {
    final kept = {for (final item in originals) ..._files(item)};
    final made = {for (final item in copies) ..._files(item)}..removeAll(kept);
    if (made.isEmpty) return;
    try {
      final fs = await fileSystem();
      for (final file in made) {
        try {
          if (await fs.exists(file)) await fs.delete(file);
        } catch (error, stackTrace) {
          AppLogger.error(
            'Deleting a copied attachment file',
            error,
            stackTrace,
          );
        }
      }
    } catch (error, stackTrace) {
      AppLogger.error('Opening files to discard copies', error, stackTrace);
    }
  }

  static Iterable<String> _files(NoteAttachment attachment) => [
    ?attachment.image?.src,
    ?attachment.recording?.src,
    ?attachment.sketch?.previewImage,
    ?attachment.sketch?.backgroundImage,
    ?attachment.sketch?.strokesFilePath,
  ].where((file) => file.isNotEmpty && !file.startsWith('http'));

  /// Copies of [attachments] that keep their ids, so embeds still resolve, and
  /// own copies of their local files, because deleting a note deletes its
  /// files. A file that cannot be copied keeps its original path.
  static Future<List<NoteAttachment>> copyAttachments(
    List<NoteAttachment> attachments, {
    FileSystem? files,
  }) async {
    await beforeCopyOverride?.call();
    FileSystem? fs;
    String? directory;
    try {
      fs = files ?? await fileSystem();
      directory = await fs.documentDir;
    } catch (error, stackTrace) {
      AppLogger.error('Opening files to copy attachments', error, stackTrace);
    }
    final copier = fs;
    final root = directory;
    Future<String?> copied(String? source) async {
      if (copier == null ||
          root == null ||
          source == null ||
          source.isEmpty ||
          source.startsWith('http')) {
        return source;
      }
      try {
        final from = await FileUtils.fixPath(source);
        final target = path.join(
          root,
          '${const Uuid().v4()}${path.extension(from)}',
        );
        return await copier.copy(from, target);
      } catch (error, stackTrace) {
        AppLogger.error('Copying an attachment file', error, stackTrace);
        return source;
      }
    }

    final copies = <NoteAttachment>[];
    for (final attachment in attachments) {
      final copy = NoteAttachment.fromJson(attachment.toJson());
      final image = copy.image;
      if (image != null) image.src = await copied(image.src) ?? image.src;
      final recording = copy.recording;
      if (recording != null) {
        recording.src = await copied(recording.src) ?? recording.src;
      }
      final sketch = copy.sketch;
      if (sketch != null) {
        sketch.previewImage = await copied(sketch.previewImage);
        sketch.backgroundImage = await copied(sketch.backgroundImage);
        sketch.strokesFilePath = await copied(sketch.strokesFilePath);
      }
      copies.add(copy);
    }
    return copies;
  }
}
