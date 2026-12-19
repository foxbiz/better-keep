import 'dart:convert';

import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/note_table.dart';
import 'package:better_keep/services/e2ee/crypto_primitives.dart';
import 'package:better_keep/services/e2ee/e2ee_service.dart';
import 'package:better_keep/services/note_content_merge.dart';
import 'package:better_keep/state.dart';
import 'package:better_keep/utils/logger.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Color;
import 'package:sqflite/sqflite.dart';

class LockDraft {
  const LockDraft({
    required this.id,
    required this.title,
    required this.content,
    this.noteId,
    this.syncId,
    this.baseTitle,
    this.baseContent,
    this.labels,
    this.color = 0,
    this.pinned = false,
    this.archived = false,
    this.readOnly = false,
  });

  factory LockDraft.fromJson(String id, Map<String, dynamic> json) => LockDraft(
    id: id,
    title: json['title'] as String,
    content: json['content'] as String,
    noteId: json['noteId'] as int?,
    syncId: json['syncId'] as String?,
    baseTitle: json['baseTitle'] as String?,
    baseContent: json['baseContent'] as String?,
    labels: json['labels'] as String?,
    color: json['color'] as int,
    pinned: json['pinned'] as bool,
    archived: json['archived'] as bool,
    readOnly: json['readOnly'] as bool,
  );

  /// Also the sync identity of a note that is created from this draft, so that
  /// an interrupted recovery never creates it twice.
  final String id;
  final String title;
  final String content;
  final int? noteId;
  final String? syncId;
  final String? baseTitle;
  final String? baseContent;
  final String? labels;
  final int color;
  final bool pinned;
  final bool archived;
  final bool readOnly;

  LockDraft rebased({
    required String title,
    required String content,
    required String? baseTitle,
    required String baseContent,
  }) => LockDraft(
    id: id,
    title: title,
    content: content,
    noteId: noteId,
    syncId: syncId,
    baseTitle: baseTitle,
    baseContent: baseContent,
    labels: labels,
    color: color,
    pinned: pinned,
    archived: archived,
    readOnly: readOnly,
  );

  Map<String, Object?> toJson() => {
    'title': title,
    'content': content,
    'noteId': noteId,
    'syncId': syncId,
    'baseTitle': baseTitle,
    'baseContent': baseContent,
    'labels': labels,
    'color': color,
    'pinned': pinned,
    'archived': archived,
    'readOnly': readOnly,
  };
}

/// Keeps unsaved edits encrypted while the user chooses a PIN, when they must
/// not be written as plain text, and restores them after the app was killed.
class LockDraftStore {
  static const table = 'lock_draft';

  // Drafts of this process belong to an editor that is still responsible.
  static final Set<String> _live = {};
  static Future<void>? _recovering;

  @visibleForTesting
  static Uint8List? masterKeyOverride;

  @visibleForTesting
  static void simulateRestart() => _live.clear();

  // Another browser tab cannot tell whether the PIN dialog is still open.
  static bool get isSupported => !kIsWeb;

  static Uint8List? get _masterKey =>
      masterKeyOverride ?? E2EEService.instance.deviceManager.getUMK();

  static Future<Uint8List> _draftKey(Uint8List masterKey, String id) async {
    final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(masterKey),
      nonce: utf8.encode(id),
      info: utf8.encode('better-keep/lock-draft/v1'),
    );
    return Uint8List.fromList(await key.extractBytes());
  }

  /// False if the draft cannot be encrypted. It is never stored as plain text.
  static Future<bool> put(
    Database db,
    LockDraft draft, {
    String? replaces,
  }) async {
    final masterKey = _masterKey;
    if (!isSupported || masterKey == null) return false;
    final sealed = await AuthenticatedCipher.encryptString(
      jsonEncode(draft.toJson()),
      await _draftKey(masterKey, draft.id),
    );
    _live.add(draft.id);
    await db.transaction((transaction) async {
      await transaction.execute(
        'CREATE TABLE IF NOT EXISTS $table ('
        'id TEXT PRIMARY KEY, nonce TEXT NOT NULL, payload TEXT NOT NULL)',
      );
      await transaction.insert(table, {
        'id': draft.id,
        'nonce': sealed.nonce,
        'payload': sealed.ciphertext,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      if (replaces != null && replaces != draft.id) {
        await remove(transaction, replaces);
      }
    });
    return true;
  }

  static Future<void> remove(DatabaseExecutor db, String id) =>
      db.delete(table, where: 'id = ?', whereArgs: [id]);

  /// Restores drafts left by an earlier run. The note was never locked, so the
  /// edits are saved as they are when the PIN dialog is cancelled.
  static Future<void> recover() =>
      _recovering ??= _recover().whenComplete(() => _recovering = null);

  static Future<void> _recover() async {
    final masterKey = _masterKey;
    if (!isSupported || masterKey == null) return;
    try {
      final db = AppState.db;
      final exists = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
        [table],
      );
      if (exists.isEmpty) return;
      for (final row in await db.query(table)) {
        final id = row['id'] as String;
        if (_live.contains(id)) continue;
        try {
          final payload = await AuthenticatedCipher.decryptString(
            row['payload'] as String,
            row['nonce'] as String,
            await _draftKey(masterKey, id),
          );
          if (!identical(AppState.db, db)) return;
          await _restore(
            db,
            LockDraft.fromJson(id, jsonDecode(payload) as Map<String, dynamic>),
          );
          await remove(db, id);
        } catch (error) {
          // Kept for the next start.
          AppLogger.log('Unsaved edits not restored (${error.runtimeType})');
        }
      }
    } catch (error) {
      AppLogger.log('Unsaved edits not checked (${error.runtimeType})');
    }
  }

  static Future<void> _restore(Database db, LockDraft draft) async {
    final created = await db.query(
      Note.model,
      columns: ['id'],
      where: 'sync_id = ?',
      whereArgs: [draft.id],
      limit: 1,
    );
    if (created.isNotEmpty) return;

    final noteId = draft.noteId;
    final note = noteId == null ? null : await Note.findById(noteId);
    if (note != null &&
        !note.locked &&
        (draft.syncId == null || note.syncId == draft.syncId)) {
      await _mergeInto(db, note, draft);
      return;
    }

    final result = await Note(
      syncId: draft.id,
      title: draft.title,
      content: draft.content,
      plainText: _plainText(draft.content),
      labels: draft.labels,
      color: Color(draft.color),
      pinned: noteId == null && draft.pinned,
      archived: noteId == null && draft.archived,
      readOnly: noteId == null && draft.readOnly,
    ).save();
    if (result < 0) throw StateError('The draft could not be saved');
  }

  static String _plainText(String content) =>
      noteDeltaPlainText(jsonDecode(content) as List<dynamic>).trim();

  static Future<void> _mergeInto(
    Database db,
    Note note,
    LockDraft draft,
  ) async {
    for (var attempt = 0; ; attempt++) {
      final stored = await note.readStoredEditorState();
      if (stored == null) throw StateError('The note could not be read');
      final merged = mergeNoteEditorContent(
        base: NoteEditorContent.parse(
          draft.baseContent,
          fallbackTitle: draft.baseTitle,
        ),
        local: NoteEditorContent.parse(draft.content),
        remote: NoteEditorContent.parse(
          stored.content,
          fallbackTitle: stored.title,
        ),
      );
      final content = merged.encode();
      // Merging again after an interruption must not repeat a paragraph.
      draft = draft.rebased(
        title: merged.title,
        content: content,
        baseTitle: stored.title,
        baseContent: stored.content,
      );
      if (!await put(db, draft)) throw StateError('The draft key is missing');
      _live.remove(draft.id);
      try {
        final result = await note.saveEditorSnapshot(
          title: merged.title,
          content: content,
          plainText: _plainText(content),
          expectedStoredContent: stored.content,
        );
        if (result < 0) throw StateError('The draft could not be saved');
        return;
      } on NoteEditorBaseChanged {
        if (attempt >= 4) rethrow;
      }
    }
  }
}
