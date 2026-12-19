import 'package:better_keep/services/storage_health_service.dart';
import 'package:better_keep/services/external_sync/sync_mutation_journal.dart';
import 'package:better_keep/services/external_sync/sync_version.dart';
import 'package:better_keep/models/note_table.dart';
import 'package:better_keep/services/cloud_operation.dart';
import 'package:better_keep/services/attachment_repair_coordinator.dart';
import 'package:better_keep/services/sync_track_store.dart';
import 'package:better_keep/services/note_sync_base.dart';
import 'package:better_keep/services/note_sync_conflict_resolver.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;

import 'package:better_keep/dialogs/snackbar.dart';
import 'package:better_keep/models/base_model.dart';
import 'package:better_keep/models/note_attachment.dart';
import 'package:better_keep/models/note_image.dart';
import 'package:better_keep/models/note_recording.dart';
import 'package:better_keep/models/sketch.dart';
import 'package:better_keep/models/note_sync_track.dart';
import 'package:better_keep/services/reminder_coordinator.dart';
import 'package:better_keep/services/encrypted_file_storage.dart';
import 'package:better_keep/services/file_system.dart';
import 'package:better_keep/services/local_data_encryption.dart';
import 'package:better_keep/services/lock_draft_store.dart';
import 'package:better_keep/services/legacy_sketch_migration_service.dart';
import 'package:better_keep/services/note_share_service.dart';
import 'package:better_keep/services/note_lock_transaction_service.dart';
import 'package:better_keep/services/new_attachment_transaction_service.dart';
import 'package:better_keep/services/note_sync_service.dart';
import 'package:better_keep/services/sketch_preview_repair_service.dart';
import 'package:better_keep/state.dart';
import 'package:better_keep/utils/encryption.dart';
import 'package:better_keep/utils/logger.dart';
import 'package:better_keep/utils/l10n_helper.dart';
import 'package:better_keep/utils/quill_config.dart';
import 'package:better_keep/utils/thumbnail_generator.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:sqflite/sqflite.dart';
import 'package:better_keep/models/reminder.dart';
import 'package:cloud_firestore/cloud_firestore.dart' hide Transaction;
import 'package:path/path.dart' as path;
import 'package:uuid/uuid.dart';

typedef NoteEvent = ModelEvent<Note>;
typedef NoteListener = ModelListener<Note>;
typedef ReminderScheduleCallback = Future<ReminderScheduleResult> Function(
  Note note,
);

Reminder? _parseReminder(Object? raw) {
  if (raw == null) return null;
  if (raw is String) {
    return Reminder.fromJson(Map<String, Object?>.from(jsonDecode(raw) as Map));
  }
  if (raw is Map) {
    return Reminder.fromJson(Map<String, Object?>.from(raw));
  }
  return null;
}

enum _AttachmentSerializationPolicy { standard, lockedPinBoundary }

enum RemoteNoteCommitResult {
  applied,
  identityConflict,
  localChanged,
  staleSession,
}

class NoteColor {
  final Color value;
  final int count;

  NoteColor(this.value, this.count);
}

class NoteUnlockException implements Exception {
  final String message;
  const NoteUnlockException(this.message);

  @override
  String toString() => message;
}

class NoteLockRemovalException extends NoteUnlockException {
  final Object? cause;

  const NoteLockRemovalException(super.message, [this.cause]);

  @override
  String toString() => cause == null ? message : '$message: $cause';
}

class NoteLockException implements Exception {
  final String message;
  final Object? cause;

  const NoteLockException(this.message, [this.cause]);

  @override
  String toString() => cause == null ? message : '$message: $cause';
}

class NoteRelockException implements Exception {
  final String message;
  final Object? cause;

  const NoteRelockException(this.message, [this.cause]);

  @override
  String toString() => cause == null ? message : '$message: $cause';
}

class NoteSketchSaveException implements Exception {
  final String message;
  final Object? cause;

  const NoteSketchSaveException(this.message, [this.cause]);

  @override
  String toString() => cause == null ? message : '$message: $cause';
}

bool _isStoredLocked(Map<String, Object?> row) =>
    row['locked'] == 1 || row['locked'] == true;

class _NoteSourceChanged implements Exception {
  const _NoteSourceChanged();
}

class NoteEditorBaseChanged implements Exception {
  const NoteEditorBaseChanged();

  @override
  String toString() => 'The stored note changed while it was being edited';
}

typedef NoteLockEdit = ({
  String title,
  String content,
  String plainText,
  String? baseContent,
});

class StoredNoteEditorState {
  const StoredNoteEditorState(this.title, this.content, this.row);

  final String? title;
  final String content;
  final Map<String, Object?> row;
}

enum NoteAttachmentCommitFailure {
  authentication,
  sourceUnavailable,
  protection,
  verification,
  persistence,
}

class NoteAttachmentCommitException implements Exception {
  final NoteAttachmentCommitFailure failure;
  final String message;
  final Object? cause;

  const NoteAttachmentCommitException(this.failure, this.message, [this.cause]);

  @override
  String toString() => cause == null ? message : '$message: $cause';
}

@immutable
class _ProtectedNoteUnlockState {
  final String? content;
  final bool locked;
  final bool unlocked;
  final String? password;

  const _ProtectedNoteUnlockState({
    required this.content,
    required this.locked,
    required this.unlocked,
    required this.password,
  });

  factory _ProtectedNoteUnlockState.capture(Note note) {
    return _ProtectedNoteUnlockState(
      content: note.content,
      locked: note._locked,
      unlocked: note._unlocked,
      password: note._password,
    );
  }

  bool matches(Note note) {
    return note.content == content &&
        note._locked == locked &&
        note._unlocked == unlocked &&
        note._password == password;
  }
}

extension NoteEventData on NoteEvent {
  Note get note => payload;
}

enum NoteType { all, archived, trashed, pinned, locked, reminder }

typedef _NoteMetadata = ({
  bool pinned,
  bool archived,
  bool trashed,
  bool readOnly,
  bool completed,
  String? labels,
  Color color,
  Reminder? reminder,
});

class Note extends BaseModel<Note> {
  static int _lastAllocatedId = 0;

  /// Allocates an opaque local ID, not a creation timestamp. Call within the
  /// insertion/reservation transaction; any supplied maximum must come from it.
  static Future<int> allocateLocalId(
    Transaction transaction, {
    int? highestStoredId,
  }) async {
    final highest =
        highestStoredId ??
        Sqflite.firstIntValue(
          await transaction.rawQuery('SELECT MAX(id) FROM note'),
        ) ??
        0;
    final now = DateTime.now().millisecondsSinceEpoch;
    final floor = highest > _lastAllocatedId ? highest : _lastAllocatedId;
    // Reserve IDs while a new note stages its protected files outside SQLite.
    _lastAllocatedId = floor >= now ? floor + 1 : now;
    return _lastAllocatedId;
  }

  static final _NoteSchema _schema = _createSchema();
  static const model = "note";

  static Future<bool> libraryIsEmpty(Database db) async =>
      (await db.rawQuery('SELECT 1 FROM $model LIMIT 1')).isEmpty;
  static const decryptionFailedContent = '{"decryption_failed": true}';

  @visibleForTesting
  static NoteLockFileOperations? lockFileOperationsOverride;

  @visibleForTesting
  static void Function(Note note, bool wasNew)? lockCommittedNotifierOverride;

  /// Pauses a lock after its detached row and journal are ready, but before the
  /// optimistic database transaction starts.
  @visibleForTesting
  static Future<void> Function(Note note)? lockBeforeCommitOverride;

  @visibleForTesting
  static Future<void> Function(Note note)? lockRemovalBeforeCommitOverride;

  @visibleForTesting
  static void Function(Note note)? lockRemovalCommittedNotifierOverride;

  @visibleForTesting
  static Future<void> Function()? legacyMigrationSyncTriggerOverride;

  @visibleForTesting
  static Future<void> Function()? protectedAttachmentRepairSyncTriggerOverride;

  @visibleForTesting
  static Future<String> Function(String content, String password)?
  pinContentEncryptOverride;

  @visibleForTesting
  static Future<String> Function(String content, String password)?
  pinContentDecryptOverride;

  @visibleForTesting
  static Future<Uint8List> Function(Uint8List bytes, String password)?
  pinAttachmentDecryptOverride;

  @visibleForTesting
  static Future<void> Function(Note note, String password)?
  unlockPostAuthenticationOverride;

  @visibleForTesting
  static LocalSketchMetadataDecryptor? localSketchMetadataDecryptOverride;

  @visibleForTesting
  static LocalSketchMetadataEncryptor? localSketchMetadataEncryptOverride;

  @visibleForTesting
  static NewAttachmentTransactionJournal? newAttachmentJournalOverride;

  @visibleForTesting
  static AttachmentSessionRead? newAttachmentReadOverride;

  @visibleForTesting
  static AttachmentSessionWrite? newAttachmentWriteOverride;

  @visibleForTesting
  static void Function()? syncTriggerOverride;

  bool _locked;
  String? syncId;
  bool pinned;
  Color color;
  bool trashed;
  bool archived;
  bool readOnly;
  String? title;
  bool completed;
  String? labels;
  String? content;
  String? _password;
  String? plainText;
  Reminder? reminder;
  DateTime? createdAt;
  DateTime? updatedAt;
  List<NoteAttachment> attachments;

  final _mutationQueue = _AsyncMutationQueue();

  bool _metadataOnly = false;

  bool _unlocked = false;

  /// Raw encrypted attachments string for async decryption.
  /// Set when attachments are encrypted and need to be decrypted in decryptFields().
  String? _rawEncryptedAttachments;
  String? _storedAttachments;

  // Cached checkbox count to avoid repeated JSON parsing
  ({int total, int checked})? _cachedCheckboxCount;
  String? _lastContentForCheckbox;

  /// Returns the count of all checkboxes and checked checkboxes in the note content
  ({int total, int checked}) get checkboxCount {
    if (content == null || content!.isEmpty) {
      return (total: 0, checked: 0);
    }

    // Return cached result if content hasn't changed
    if (_cachedCheckboxCount != null && _lastContentForCheckbox == content) {
      return _cachedCheckboxCount!;
    }

    try {
      final parsed = json.decode(content!) as List;
      int total = 0;
      int checked = 0;

      for (final item in parsed) {
        if (item is Map<String, dynamic>) {
          final attributes = item['attributes'];
          if (attributes is Map<String, dynamic>) {
            // Check for unchecked checkbox (list: "unchecked")
            if (attributes['list'] == 'unchecked') {
              total++;
            }
            // Check for checked checkbox (list: "checked")
            else if (attributes['list'] == 'checked') {
              total++;
              checked++;
            }
          }
        }
      }

      _cachedCheckboxCount = (total: total, checked: checked);
      _lastContentForCheckbox = content;
      return _cachedCheckboxCount!;
    } catch (e) {
      return (total: 0, checked: 0);
    }
  }

  bool get locked => _locked;
  bool get unlocked => _unlocked;
  String? get password => _password;

  /// Restores PIN-protected in-memory content and clears the cached password.
  ///
  /// The transition is atomic and throws [NoteRelockException] without clearing
  /// the PIN when encryption, verification, or the optimistic state guard fails.
  Future<void> clearPassword() =>
      _enqueueMutation(_clearPasswordWithinMutation);

  Future<void> _clearPasswordWithinMutation() async {
    if (!_locked) {
      _password = null;
      _unlocked = false;
      return;
    }

    if (!_unlocked) {
      _clearPlaintextBodyCaches();
      _password = null;
      return;
    }

    for (var attempt = 0; attempt < 2; attempt++) {
      final password = _password;
      if (password == null || password.isEmpty) {
        throw const NoteRelockException(
          'Cannot forget the PIN while the locked note is unprotected',
        );
      }

      final plainContent = content ?? '';
      final plainTextSnapshot = plainText;
      late final String protectedContent;
      late final String verifiedContent;
      try {
        protectedContent = await _encryptPinContent(plainContent, password);
        verifiedContent = await _decryptPinContent(protectedContent, password);
      } catch (error) {
        throw NoteRelockException(
          'Failed to restore protected note content',
          error,
        );
      }

      if (verifiedContent != plainContent) {
        throw const NoteRelockException(
          'Protected note content failed verification',
        );
      }

      final stateIsUnchanged =
          _locked &&
          _unlocked &&
          _password == password &&
          content == plainContent &&
          plainText == plainTextSnapshot;
      if (!stateIsUnchanged) {
        if (attempt == 0) continue;
        throw const NoteRelockException(
          'The note changed while its PIN was being forgotten',
        );
      }

      content = protectedContent;
      _clearPlaintextBodyCaches();
      _clearSketchStrokes(attachments);
      _password = null;
      _unlocked = false;
      return;
    }
  }

  void _clearPlaintextBodyCaches() {
    plainText = '';
    _cachedCheckboxCount = null;
    _lastContentForCheckbox = null;
  }

  static Future<String> _encryptPinContent(String content, String password) {
    return (pinContentEncryptOverride ?? encrypt)(content, password);
  }

  static Future<String> _decryptPinContent(String content, String password) {
    return (pinContentDecryptOverride ?? decrypt)(content, password);
  }

  /// Returns true if the note has any checkboxes
  bool get hasCheckboxes => checkboxCount.total > 0;

  /// Returns the progress of checked checkboxes (0.0 to 1.0)
  double get checkboxProgress {
    final count = checkboxCount;
    if (count.total == 0) return 0.0;
    return count.checked / count.total;
  }

  static Future<void> createTable(Database db) {
    return _schema.createTable(db);
  }

  static Future<void> upgradeTable(
    Database db,
    int oldVersion,
    int newVersion,
  ) {
    return _schema.upgradeTable(db, oldVersion, newVersion);
  }

  static Future<List<Note>> get(
    NoteType type, [
    List<String>? filterLabels,
    String? searchQuery,
    bool matchAllLabels = true,
  ]) {
    return _schema.get([
      type,
      filterLabels,
      searchQuery,
      null,
      null,
      matchAllLabels,
    ]);
  }

  /// Metadata-only notes reject persistence. Await mutations to handle the
  /// resulting StateError. Scheduling re-reads the full note under its per-note
  /// lock; notification planning needs display content.
  /// Row order is unspecified; the notification planner sorts by due time/id.
  static Future<List<Note>> getForReminderReconciliation({
    bool includeNotificationContent = false,
  }) async {
    final rows = await AppState.db.query(
      model,
      columns: includeNotificationContent
          ? null
          : const ['id', 'reminder', 'completed', 'trashed'],
      where: includeNotificationContent
          ? 'trashed = 0 AND archived = 0 AND completed = 0 AND reminder IS NOT NULL'
          : 'trashed = 0 AND archived = 0',
    );
    if (!includeNotificationContent) {
      return rows
          .map((row) => Note.fromJson(row).._metadataOnly = true)
          .toList();
    }
    final notificationRows = rows.where(
      (row) =>
          _parseReminder(row['reminder'])?.type == ReminderType.notification,
    );
    return _schema.decodeRows(notificationRows.toList());
  }

  static Future<int> count(
    NoteType type, [
    List<String>? filterLabels,
    String? searchQuery,
    bool matchAllLabels = true,
  ]) {
    return _schema.count([
      type,
      filterLabels,
      searchQuery,
      null,
      null,
      matchAllLabels,
    ]);
  }

  static Future<List<Note>> filterByColor(Color color) {
    return _schema.get([NoteType.all, null, null, color.toARGB32().toString()]);
  }

  static Future<int> countByColor(Color color) {
    return _schema.count([
      NoteType.all,
      null,
      null,
      color.toARGB32().toString(),
    ]);
  }

  static Future<List<Note>> filterByLabels(
    List<String>? filterLabels, {
    bool matchAllLabels = true,
  }) {
    return _schema.get([
      NoteType.all,
      filterLabels,
      null,
      null,
      filterLabels == null,
      matchAllLabels,
    ]);
  }

  static Future<int> countByLabels(
    List<String>? filterLabels, {
    bool matchAllLabels = true,
  }) {
    return _schema.count([
      NoteType.all,
      filterLabels,
      null,
      null,
      filterLabels == null,
      matchAllLabels,
    ]);
  }

  static List<String> normalizeLabelNames(Iterable<String> labels) => labels
      .map((label) => label.trim())
      .where((label) => label.isNotEmpty)
      .toSet()
      .toList(growable: false);

  bool matchesLabels(Iterable<String> selected, {bool matchAllLabels = true}) {
    final requiredLabels = normalizeLabelNames(selected);
    if (requiredLabels.isEmpty) return true;
    final ownLabels = normalizeLabelNames((labels ?? '').split(',')).toSet();
    return matchAllLabels
        ? requiredLabels.every(ownLabels.contains)
        : requiredLabels.any(ownLabels.contains);
  }

  static Future<List<NoteColor>> getAllColors() async {
    final rows = await AppState.db.rawQuery('''
        SELECT DISTINCT color, COUNT(*) as count
        FROM note
        WHERE trashed = 0 AND archived = 0
        GROUP BY color
        ORDER BY color ASC;
      ''');
    return rows.map((row) {
      final colorValue = int.tryParse(row['color'] as String? ?? '') ?? 0;
      final count = row['count'] as int? ?? 0;
      return NoteColor(Color(colorValue), count);
    }).toList();
  }

  String get body {
    if (_locked) {
      return currentAppLocalizations().lockedNoteReminder;
    } else if (content != null) {
      var plainText = noteDeltaPlainText(
        document?.toDelta().toJson() ?? const [],
      );
      if (plainText.length > 240) {
        plainText = '${plainText.substring(0, 240)}...';
      }
      return plainText;
    } else {
      return currentAppLocalizations().notesReminder;
    }
  }

  bool get hasReminder {
    return reminder != null;
  }

  bool get hasReminderExpired {
    return reminder?.isOverdueAt(DateTime.now()) ?? false;
  }

  /// Check if this note has an active "All Day" reminder for today
  bool get isAllDayReminderActive {
    if (reminder == null || !reminder!.isAllDay || completed) {
      return false;
    }
    final now = DateTime.now();
    final reminderDate = reminder!.dateTime;
    return reminderDate.year == now.year &&
        reminderDate.month == now.month &&
        reminderDate.day == now.day;
  }

  Document? get document {
    if (content == null || content!.isEmpty) {
      return null;
    }

    // Skip if note is locked - content is encrypted
    if (_locked && !_unlocked) {
      return null;
    }

    // Skip if content is locally encrypted (shouldn't happen but handle defensively)
    if (content!.startsWith('ENC:')) {
      AppLogger.log(
        'Warning: Note $id has encrypted content in document getter',
      );
      return null;
    }

    try {
      var parsed = json.decode(content!) as List;
      if (parsed.length >= 2 && parsed[1]["attributes"]?["header"] == 1) {
        parsed = parsed.sublist(2);
      }

      if (parsed.isEmpty) {
        return null;
      }

      return documentFromJsonSafe(parsed);
    } catch (e) {
      // Log parse errors to help debug corrupted content (but not for locked notes)
      if (!_locked) {
        AppLogger.error('Warning: Failed to parse note document (id=$id)', e);
      }
      return null;
    }
  }

  bool get isEmpty {
    final hasTitle = title != null && title!.trim().isNotEmpty;
    final hasContent = plainText != null && plainText!.trim().isNotEmpty;
    return !hasTitle && !hasContent && attachments.isEmpty;
  }

  List<NoteImage> get images {
    return List.unmodifiable(
      attachments
          .where((attachment) => attachment.type == AttachmentType.image)
          .map((attachment) => attachment.image!),
    );
  }

  List<SketchData> get sketches {
    return List.unmodifiable(
      attachments
          .where((attachment) => attachment.type == AttachmentType.sketch)
          .map((attachment) => attachment.sketch!),
    );
  }

  /// Returns audio recordings attached to this note
  List<NoteRecording> get recordings {
    return List.unmodifiable(
      attachments
          .where((attachment) => attachment.type == AttachmentType.audio)
          .map((attachment) => attachment.recording!),
    );
  }

  Future<NoteSyncTrack?> get syncTrack async {
    if (id == null) {
      return null;
    }

    return await NoteSyncTrack.getByLocalId(id!) ??
        NoteSyncTrack(localId: id!, action: SyncAction.upload);
  }

  Note({
    super.id,
    this.syncId,
    this.title,
    this.labels,
    this.content,
    this.reminder,
    this.plainText,
    this.createdAt,
    this.updatedAt,
    // Keep the public constructor argument separate from its private backing
    // field so callers can continue using `Note(locked: ...)`.
    bool locked = false,
    this.pinned = false,
    this.trashed = false,
    this.archived = false,
    this.readOnly = false,
    this.completed = false,
    this.color = Colors.transparent,
    List<NoteAttachment>? attachments,
    // ignore: prefer_initializing_formals
  }) : _locked = locked,
       attachments = attachments ?? [];

  factory Note.fromJson(Map<String, dynamic> obj, {bool strict = false}) {
    final locked = (obj['locked'] == 1 || obj['locked'] == true) ? true : false;

    int colorValue =
        0; // Default to transparent/black (0) or some other default
    if (obj['color'] != null) {
      if (obj['color'] is int) {
        colorValue = obj['color'];
      } else {
        colorValue = int.tryParse(obj['color'].toString()) ?? 0;
      }
    }

    List<NoteAttachment> parsedAttachments = [];
    String? rawAttachmentsStr;
    if (obj['attachments'] != null) {
      final attachmentsData = obj['attachments'];
      if (attachmentsData is String) {
        if (LocalDataEncryption.isEncrypted(attachmentsData)) {
          rawAttachmentsStr = attachmentsData;
        } else {
          try {
            parsedAttachments = (json.decode(attachmentsData) as List)
                .map((e) => NoteAttachment.fromJson(e, strict: strict))
                .toList();
          } catch (e) {
            if (strict) rethrow;
            AppLogger.error('Error parsing attachments in fromJson', e);
          }
        }
      } else if (attachmentsData is List) {
        parsedAttachments = attachmentsData
            .map(
              (e) => NoteAttachment.fromJson(
                e as Map<String, dynamic>,
                strict: strict,
              ),
            )
            .toList();
      } else if (strict) {
        throw const FormatException('Invalid note attachments');
      }
    }

    final note = Note(
      locked: locked,
      id: obj['id'] ?? -1,
      syncId: obj['sync_id'] as String?,
      title: obj['title'] ?? '',
      labels: obj['labels'] ?? '',
      content: obj['content'] ?? '',
      plainText: obj['plain_text'] ?? '',
      attachments: parsedAttachments,
      completed: (obj['completed'] == 1 || obj['completed'] == true)
          ? true
          : false,
      reminder: _parseReminder(obj['reminder']),
      createdAt: obj['created_at'] is Timestamp
          ? (obj['created_at'] as Timestamp).toDate()
          : DateTime.tryParse(
                  obj['created_at']?.toString() ??
                      DateTime.now().toIso8601String(),
                ) ??
                DateTime.now(),
      updatedAt: obj['updated_at'] is Timestamp
          ? (obj['updated_at'] as Timestamp).toDate()
          : DateTime.tryParse(
                  obj['updated_at']?.toString() ??
                      DateTime.now().toIso8601String(),
                ) ??
                DateTime.now(),
      archived: (obj['archived'] == 1 || obj['archived'] == true)
          ? true
          : false,
      trashed: (obj['trashed'] == 1 || obj['trashed'] == true) ? true : false,
      readOnly: (obj['read_only'] == 1 || obj['read_only'] == true)
          ? true
          : false,
      pinned: (obj['pinned'] == 1 || obj['pinned'] == true) ? true : false,
      color: Color(colorValue),
    );

    if (obj['attachments'] case final String value) {
      note._storedAttachments = value;
    }
    // Store raw encrypted attachments string for async decryption
    if (rawAttachmentsStr != null) {
      note._rawEncryptedAttachments = rawAttachmentsStr;
    }

    return note;
  }

  void _assignRemoteJson(Map<String, dynamic> obj) {
    syncId = obj['sync_id'] as String? ?? syncId;
    if (obj['created_at'] is String) {
      createdAt = DateTime.parse(obj['created_at'] as String);
    }
    pinned = obj['pinned'] == 1;
    _locked = obj['locked'] == 1;
    trashed = obj['trashed'] == 1;
    archived = obj['archived'] == 1;
    readOnly = obj['read_only'] == 1;
    completed = obj['completed'] == 1;
    title = obj['title'] as String?;
    labels = obj['labels'] as String?;
    final colorValue = obj['color'];
    if (colorValue != null) {
      color = Color(int.tryParse(colorValue.toString()) ?? 0xFFFFFFFF);
    }
    content = obj['content'] as String?;
    plainText = obj['plain_text'] as String?;

    if (obj['updated_at'] != null) {
      updatedAt = DateTime.parse(obj['updated_at'] as String);
    } else {
      updatedAt = DateTime.now();
    }

    if (obj.containsKey('reminder')) {
      final reminderData = obj['reminder'];
      reminder = _parseReminder(reminderData);
    }

    // Handle attachments - can be List<NoteAttachment>, JSON string, or List<dynamic>
    if (obj['attachments'] != null) {
      final attachmentsData = obj['attachments'];
      if (attachmentsData is List<NoteAttachment>) {
        // Already parsed NoteAttachment objects (from sync service)
        attachments = attachmentsData;
      } else if (attachmentsData is String) {
        // JSON string from database
        attachments = (json.decode(attachmentsData) as List)
            .map((e) => NoteAttachment.fromJson(e as Map<String, dynamic>))
            .toList();
      } else if (attachmentsData is List) {
        // List of maps (from Firebase)
        attachments = attachmentsData
            .map((e) => NoteAttachment.fromJson(e as Map<String, dynamic>))
            .toList();
      }
    }
  }

  Future<Note> updateFromJson(Map<String, dynamic> obj) async {
    _assignRemoteJson(obj);
    // Pass false to prevent triggering a sync back to Firebase
    // This method is called when syncing FROM remote, not for local changes
    requireCloudOperation();
    if (await save(false, ModelChangeOrigin.remoteSync) < 0) {
      throw StateError('Remote note could not be persisted');
    }
    return this;
  }

  /// A numeric local ID is only a placement hint, never proof of ownership.
  /// Legacy rows without a sync ID need an established matching sync track.
  static bool matchesRemoteIdentity(
    String remoteId,
    Map<String, Object?>? row,
    Map<String, Object?>? track,
  ) {
    final noteIdentity = row?['sync_id'];
    final trackedIdentity = track?['remote_id'];
    if (trackedIdentity != null && trackedIdentity != remoteId) return false;
    if (row == null) return true;
    if (noteIdentity == null || noteIdentity == '') {
      return trackedIdentity == remoteId;
    }
    return noteIdentity == remoteId;
  }

  /// Preparation is detached from the stored row. A local write during file
  /// preparation invalidates the snapshot; a retry compares logical versions.
  Future<RemoteNoteCommitResult> applyRemoteIfUnchanged({
    required Database database,
    required Map<String, Object?>? expectedRow,
    required Map<String, Object?>? expectedSyncRow,
    required Map<String, dynamic> incoming,
    required Future<bool> Function(Transaction) commitAttachments,
    required SyncVersion incomingVersion,
    void Function()? onMerged,
  }) async {
    _requireCompleteNote();
    if (incomingVersion.kind != SyncEntityKind.note ||
        incomingVersion.deleted ||
        incomingVersion.entityId != incoming['sync_id']) {
      throw const FormatException(
        'Incoming note does not match its sync version',
      );
    }
    if (!matchesRemoteIdentity(
      incomingVersion.entityId,
      expectedRow,
      expectedSyncRow,
    )) {
      return RemoteNoteCommitResult.identityConflict;
    }
    _assignRemoteJson(incoming);
    await _migrateSketchesToStrokesFiles();
    final row = await toJsonAsync();
    row['created_at'] ??= DateTime.now().toIso8601String();
    if (!cloudOperationIsCurrent()) return RemoteNoteCommitResult.staleSession;
    Note? merged;
    final result = await database.transaction((txn) async {
      requireCloudOperation();
      final notes = await txn.query(model, where: 'id = ?', whereArgs: [id]);
      final tracks = await txn.query(
        NoteSyncTrack.model,
        where: 'local_id = ?',
        whereArgs: [id],
      );
      final currentRow = notes.isEmpty ? null : notes.single;
      final currentTrack = tracks.isEmpty ? null : tracks.single;
      if (!matchesRemoteIdentity(
        incomingVersion.entityId,
        currentRow,
        currentTrack,
      )) {
        return RemoteNoteCommitResult.identityConflict;
      }
      final currentVersion = await SyncMutationJournal.current(
        txn,
        SyncEntityKind.note,
        incomingVersion.entityId,
      );
      final conflict = await NoteSyncBase.detect(
        txn,
        incomingVersion,
        linear: true,
      );
      if (!mapEquals(currentRow, expectedRow) ||
          !mapEquals(currentTrack, expectedSyncRow) ||
          (conflict == null &&
              currentVersion != null &&
              incomingVersion.compareTo(currentVersion) < 0)) {
        return RemoteNoteCommitResult.localChanged;
      }
      requireCloudOperation();
      if (!await commitAttachments(txn)) {
        return RemoteNoteCommitResult.localChanged;
      }
      await SyncMutationJournal.withoutCapture(txn, () async {
        if (currentRow == null) {
          await txn.insert(model, row);
        } else {
          await txn.update(model, row, where: 'id = ?', whereArgs: [id]);
        }
        await SyncMutationJournal.received(txn, incomingVersion, id.toString());
      });
      final syncRow = {
        ...?currentTrack,
        'local_id': id,
        'remote_id': syncId,
        'action': SyncAction.upload.name,
        'status': SyncStatus.synced.name,
        'created_at':
            currentTrack?['created_at'] ?? DateTime.now().toIso8601String(),
        'updated_at':
            currentTrack?['updated_at'] ?? DateTime.now().toIso8601String(),
      };
      if (currentTrack == null) {
        await txn.insert(NoteSyncTrack.model, syncRow);
      } else {
        await txn.update(
          NoteSyncTrack.model,
          syncRow,
          where: 'id = ?',
          whereArgs: [currentTrack['id']],
        );
      }
      if (conflict != null) {
        merged = await NoteSyncConflictResolver.resolve(
          txn,
          conflict: conflict,
          incoming: incomingVersion,
          localRow: currentRow,
          localId: id!,
        );
      }
      // Throwing here rolls back every write if the session changed mid-commit.
      requireCloudOperation();
      return RemoteNoteCommitResult.applied;
    });
    if (merged case final stored?) {
      _adoptResolvedFields(stored);
      onMerged?.call();
    }
    return result;
  }

  void _adoptResolvedFields(Note stored) {
    _locked = stored._locked;
    title = stored.title;
    content = stored.content;
    plainText = stored.plainText;
    updatedAt = stored.updatedAt;
    _copyMetadataFrom(stored, attachments: true);
  }

  bool _differentIdentity(Map<String, Object?> row) {
    final stored = row['sync_id'];
    return stored is String &&
        stored.isNotEmpty &&
        (syncId?.isNotEmpty ?? false) &&
        syncId != stored;
  }

  String _identityFor(Map<String, Object?>? storedRow) {
    final stored = storedRow?['sync_id'];
    if (stored is String && stored.isNotEmpty) return stored;
    final current = syncId;
    if (current != null && current.isNotEmpty) return current;
    return const Uuid().v4();
  }

  void _copyMetadataFrom(Note stored, {required bool attachments}) {
    pinned = stored.pinned;
    archived = stored.archived;
    trashed = stored.trashed;
    readOnly = stored.readOnly;
    completed = stored.completed;
    labels = stored.labels;
    color = stored.color;
    reminder = stored.reminder;
    if (attachments) {
      _adoptAttachments(stored.attachments);
      _storedAttachments = stored._storedAttachments;
    }
  }

  void _adoptAttachments(List<NoteAttachment> stored) {
    String payload(NoteAttachment attachment) =>
        json.encode(attachment.toJson()..remove('id'));
    final held = [...attachments];
    attachments = [
      for (final incoming in stored)
        () {
          final index = held.indexWhere(
            (attachment) =>
                (incoming.id != null && attachment.id == incoming.id) ||
                ((incoming.id == null || attachment.id == null) &&
                    payload(attachment) == payload(incoming)),
          );
          if (index < 0) return incoming;
          final kept = held.removeAt(index);
          kept.id ??= incoming.id;
          if (payload(kept) != payload(incoming)) {
            final image = kept.image, sketch = kept.sketch;
            final recording = kept.recording;
            if (kept.type == incoming.type &&
                image != null &&
                incoming.image != null) {
              image.assignFrom(incoming.image!);
            } else if (kept.type == incoming.type &&
                sketch != null &&
                incoming.sketch != null) {
              sketch.assignFrom(incoming.sketch!);
            } else if (kept.type == incoming.type &&
                recording != null &&
                incoming.recording != null) {
              recording.assignFrom(incoming.recording!);
            } else {
              kept
                ..type = incoming.type
                ..image = incoming.image
                ..sketch = incoming.sketch
                ..recording = incoming.recording;
            }
          }
          return kept;
        }(),
    ];
  }

  /// Recovery must not offer an editable model after silently dropping data.
  /// Strict reads fail without modifying the durable source row.
  static Future<Note> fromJsonAsync(
    Map<String, dynamic> obj, {
    bool strict = false,
  }) async {
    final note = Note.fromJson(obj, strict: strict);
    await note.decryptFields(strict: strict);
    return note;
  }

  Future<void> decryptFields({bool strict = false}) async {
    final localEncryption = LocalDataEncryption.instance;

    // Decrypt content
    if (content != null && content!.isNotEmpty) {
      final encrypted = LocalDataEncryption.isEncrypted(content!);
      content = await localEncryption.decryptString(content!);
      if (strict && encrypted && content!.isEmpty) {
        throw const FormatException('Note content could not be decoded');
      }
    }

    if (_rawEncryptedAttachments != null) {
      try {
        final decryptedStr = await localEncryption.decryptString(
          _rawEncryptedAttachments!,
        );
        final List attachmentList = json.decode(decryptedStr);
        attachments = attachmentList
            .map(
              (a) => NoteAttachment.fromJson(
                a as Map<String, dynamic>,
                strict: strict,
              ),
            )
            .toList();
        _rawEncryptedAttachments = null;
      } catch (e) {
        if (strict) rethrow;
        AppLogger.error('Error decrypting attachments', e);
      }
    }

    for (final attachment in attachments) {
      if (attachment.type == AttachmentType.sketch &&
          attachment.sketch != null &&
          attachment.sketch!.hasEncryptedMetadata) {
        // Local attachment encryption is not a substitute for the note PIN.
        // Locked sketches keep this deprecated value opaque until the PIN has
        // authenticated the migration that removes or re-protects it.
        if (_locked) continue;
        try {
          final decryptedMetadata = await localEncryption.decryptString(
            attachment.sketch!.encryptedMetadata!,
          );
          final metadata =
              json.decode(decryptedMetadata) as Map<String, dynamic>;

          attachment.sketch!.strokes = (metadata['strokes'] as List)
              .map((e) => SketchStroke.parse(e as String))
              .toList();
          attachment.sketch!.backgroundColor = Color(
            metadata['bgColor'] as int? ?? 0xFFFFFFFF,
          );
          attachment.sketch!.pagePattern = PagePattern.values.firstWhere(
            (e) => e.name == metadata['pagePattern'],
            orElse: () => PagePattern.blank,
          );
          attachment.sketch!.encryptedMetadata = null;
          attachment.sketch!.markStrokesHydrated();
        } catch (e) {
          if (strict) rethrow;
          AppLogger.error('Error decrypting sketch metadata', e);
        }
      }
    }
    if (strict) validateReadableContent();
  }

  /// Checks recovery content without rewriting legacy Delta data. PIN ciphertext
  /// stays opaque until authenticated, including notes that remain PIN-protected
  /// while their current in-memory body is unlocked.
  void validateReadableContent() {
    if ((_locked && !_unlocked) || content == null || content!.isEmpty) return;
    try {
      final operations = json.decode(content!);
      if (operations is! List) throw const FormatException();
      // Cells are Delta documents too. Visit populated cells iteratively so
      // legacy nested tables receive the same validation as the outer note.
      final pending = <List<dynamic>>[operations];
      while (pending.isNotEmpty) {
        final delta = pending.removeLast();
        for (final operation in delta) {
          if (operation is! Map<String, dynamic> ||
              (operation['insert'] is! String && operation['insert'] is! Map) ||
              operation.containsKey('retain') ||
              operation.containsKey('delete') ||
              (operation['attributes'] != null &&
                  operation['attributes'] is! Map<String, dynamic>)) {
            throw const FormatException();
          }
          // Quill checks cardinality only with an assert and does not invoke
          // the app's embed builders while parsing a document.
          if (operation['insert'] case final Map embed) {
            if (embed.length != 1) throw const FormatException();
            final payload = embed.values.single;
            switch (embed.keys.single) {
              case NoteTableData.type:
                final table = NoteTableData.fromJson(payload);
                for (final key in table.cells.keys) {
                  final coordinates = key.split(':');
                  if (coordinates.length != 2 ||
                      coordinates.any((value) => int.tryParse(value) == null)) {
                    throw const FormatException();
                  }
                }
                pending.addAll(table.cells.values);
              case 'note-attachment':
                if (payload is! Map<String, dynamic> ||
                    payload['id'] is! String ||
                    payload['src'] is! String) {
                  throw const FormatException();
                }
              case BlockEmbed.imageType:
              case BlockEmbed.videoType:
                if (payload is! String) throw const FormatException();
              default:
                // The editor has no builder for an unknown embed type.
                throw const FormatException();
            }
          }
        }
        documentFromJsonSafe(delta).close();
      }
    } catch (_) {
      throw const FormatException('Note content could not be decoded');
    }
  }

  @override
  void notify(
    String event, [
    bool trackSync = true,
    ModelChangeOrigin origin = ModelChangeOrigin.local,
  ]) async {
    StorageHealthService.instance.reportWriteSuccess();
    super.notifyWithOrigin(event, origin);

    if (!trackSync) return;

    if (id == null) {
      AppLogger.log(
        "Cannot create SyncTrack for note without ID while notifying $event",
      );
      return;
    }

    final action = switch (event) {
      "created" => SyncAction.upload,
      "updated" => SyncAction.upload,
      "deleted" => SyncAction.delete,
      _ => null,
    };

    if (action == null) {
      return;
    }

    final track =
        await syncTrack ?? NoteSyncTrack(localId: id!, action: action);
    await track.setAction(action);
    final triggerSync = syncTriggerOverride;
    if (triggerSync != null) {
      triggerSync();
    } else {
      NoteSyncService().sync();
    }
  }

  /// Password-protects the note and all locally referenced source files.
  ///
  /// The transition is fail-closed: [NoteLockException] is thrown unless all
  /// required files are staged, verified, and committed atomically.
  /// Removes the encrypted draft [draftId] together with the lock commit, so
  /// its text cannot come back unlocked.
  Future<void> lock(String password, {NoteLockEdit? edit, String? draftId}) =>
      _enqueueMutation(() => _lockWithinMutation(password, edit, draftId));

  Future<void> _lockWithinMutation(
    String password,
    NoteLockEdit? edit,
    String? draftId,
  ) async {
    if (_locked) {
      return;
    }

    if (password.isEmpty) {
      throw const NoteLockException('A PIN is required to lock this note');
    }

    final source = _NoteLockStateFingerprint.capture(this);
    final authenticatedContent = edit?.content ?? content ?? '';
    final authenticatedPlainText = edit?.plainText ?? plainText;
    final originalId = id;
    final wasNew = originalId == null;
    Map<String, Object?>? expectedRow;
    if (!wasNew) {
      late final List<Map<String, Object?>> rows;
      try {
        rows = await AppState.db.query(
          model,
          where: 'id = ?',
          whereArgs: [originalId],
          limit: 1,
        );
      } catch (error) {
        throw NoteLockException(
          'Unable to read the note before locking',
          error,
        );
      }
      if (rows.isEmpty) {
        if (edit != null) throw const NoteEditorBaseChanged();
        throw const NoteLockException(
          'The note no longer exists locally; reload it before locking',
        );
      }
      expectedRow = Map<String, Object?>.from(rows.single);
      if (_isStoredLocked(expectedRow)) {
        if (edit != null) throw const NoteEditorBaseChanged();
        throw const NoteLockException(
          'The note was locked elsewhere; reload it before locking',
        );
      }
      late final Note stored;
      try {
        stored = await Note.fromJsonAsync(expectedRow, strict: true);
      } catch (error) {
        throw NoteLockException(
          'Unable to read the note before locking',
          error,
        );
      }
      if (!source.matches(this)) {
        throw const NoteLockException(
          'The note changed while preparing the lock',
        );
      }
      if (stored.content != (edit?.baseContent ?? content ?? '') ||
          (edit == null && stored.title != (title ?? '')) ||
          _differentIdentity(expectedRow)) {
        if (edit != null) throw const NoteEditorBaseChanged();
        throw const NoteLockException('The note changed before locking');
      }
      _copyMetadataFrom(
        stored,
        attachments: _storedAttachments != stored._storedAttachments,
      );
    }

    final stateFingerprint = wasNew
        ? source
        : _NoteLockStateFingerprint.capture(this);
    late final NoteLockFileOperations operations;
    late final NoteLockJournal journal;
    try {
      operations =
          lockFileOperationsOverride ?? await NoteLockFileOperations.platform();
      journal = NoteLockJournal(await AppState.prefs);
    } catch (error) {
      throw NoteLockException(
        'Unable to initialize protected file storage',
        error,
      );
    }

    final transactionService = NoteLockTransactionService(operations);
    NoteLockJournalRecord? activeRecord;
    var databaseCommitted = false;

    try {
      final noteId =
          originalId ?? await AppState.db.transaction<int>(allocateLocalId);
      final encryptedContent = await encrypt(authenticatedContent, password);
      final workingAttachments = _deepCopyAttachments(attachments);

      // Thumbnails are optional presentation data. Failure leaves a locked-card
      // placeholder but must not weaken the source-file transaction.
      await _generateMissingAttachmentThumbnails(workingAttachments);
      final preparation = await transactionService.prepare(
        noteId: noteId,
        attachments: workingAttachments,
        password: password,
        journal: journal,
      );
      activeRecord = preparation.journalRecord;

      preparation.apply(workingAttachments);
      _clearSketchStrokes(workingAttachments);
      final proposedUpdatedAt = DateTime.now();
      final proposedCreatedAt =
          createdAt ??
          (wasNew
              ? proposedUpdatedAt
              : DateTime.tryParse(
                  expectedRow?['created_at']?.toString() ?? '',
                ));
      final identity = _identityFor(expectedRow);
      final detached = Note(
        id: noteId,
        syncId: identity,
        title: edit?.title ?? title,
        labels: labels,
        content: encryptedContent,
        reminder: reminder,
        plainText: '',
        createdAt: proposedCreatedAt,
        updatedAt: proposedUpdatedAt,
        locked: true,
        pinned: pinned,
        trashed: trashed,
        archived: archived,
        readOnly: readOnly,
        completed: completed,
        color: color,
        attachments: workingAttachments,
      );
      detached._password = password;
      detached._unlocked = false;

      final row = await detached.toJsonAsync();
      row['id'] = noteId;
      final attachmentsValue = row['attachments'] as String;
      activeRecord = activeRecord.readyForCommit(attachmentsValue);
      await journal.put(activeRecord);

      await lockBeforeCommitOverride?.call(this);
      if (!stateFingerprint.matches(this)) {
        throw StateError(
          'The note changed in memory while it was being locked; retry the lock',
        );
      }

      await _commitLockTransaction(
        noteId: noteId,
        row: row,
        expectedRow: expectedRow,
        wasNew: wasNew,
        replacements: activeRecord.replacements,
        draftId: draftId,
      );
      databaseCommitted = true;

      // Publish the protected state only after SQLite and file tracking commit.
      // No await belongs in this block: observers must never see a partial
      // in-memory transition.
      id = noteId;
      syncId = identity;
      title = detached.title;
      _storedAttachments = attachmentsValue;
      if (!_publishAttachments(attachments, workingAttachments)) {
        attachments = workingAttachments;
      }
      // Supplying the PIN authenticates the editor's current process session.
      // SQLite and the canonical attachment files remain protected, while the
      // live model keeps plaintext content so subsequent queued edits can be
      // serialized safely with the cached PIN.
      content = authenticatedContent;
      plainText = authenticatedPlainText;
      _password = password;
      _locked = true;
      _unlocked = true;
      updatedAt = proposedUpdatedAt;
      createdAt = proposedCreatedAt;
    } catch (error, stackTrace) {
      if (!databaseCommitted && activeRecord != null) {
        try {
          final retainedPaths =
              await NoteFileReferenceService.databaseReferencedLocalPaths(
                AppState.db,
              );
          final cleaned = await transactionService.cleanupStaged(
            activeRecord,
            retainedPaths: retainedPaths,
          );
          if (cleaned) {
            await journal.remove(activeRecord.transactionId);
          }
        } catch (cleanupError, cleanupStackTrace) {
          AppLogger.error(
            'Failed to safely clear rolled-back note-lock files',
            cleanupError,
            cleanupStackTrace,
          );
        }
      }

      AppLogger.error('Error locking note', error, stackTrace);
      if (error is NoteLockException ||
          (edit != null && error is NoteEditorBaseChanged)) {
        rethrow;
      }
      throw NoteLockException('Failed to lock note', error);
    }

    final committedNotifier = lockCommittedNotifierOverride;
    if (committedNotifier != null) {
      committedNotifier(this, wasNew);
    } else {
      _notifyPersistedChange(
        wasNew ? 'created' : 'updated',
        true,
        ModelChangeOrigin.local,
      );
    }

    // The committed note references only verified encrypted copies. Cleanup is
    // journaled and may safely continue on the next startup if deletion fails.
    try {
      final retainedPaths =
          await NoteFileReferenceService.databaseReferencedLocalPaths(
            AppState.db,
          );
      final cleaned = await transactionService.cleanupOriginals(
        activeRecord,
        retainedPaths: retainedPaths,
      );
      if (cleaned) {
        await journal.remove(activeRecord.transactionId);
      }
    } catch (error, stackTrace) {
      AppLogger.error(
        'Locked note committed; original-file cleanup will retry at startup',
        error,
        stackTrace,
      );
    }
  }

  Future<void> _commitLockTransaction({
    required int noteId,
    required Map<String, Object?> row,
    required Map<String, Object?>? expectedRow,
    required bool wasNew,
    required List<NoteLockFileReplacement> replacements,
    String? draftId,
  }) async {
    await AppState.db.transaction((transaction) async {
      if (draftId != null) await LockDraftStore.remove(transaction, draftId);
      if (wasNew) {
        final existing = await transaction.query(
          model,
          columns: ['id'],
          where: 'id = ?',
          whereArgs: [noteId],
          limit: 1,
        );
        if (existing.isNotEmpty) {
          throw StateError('A note with this ID was created concurrently');
        }
        await transaction.insert(model, row);
      } else {
        final currentRows = await transaction.query(
          model,
          where: 'id = ?',
          whereArgs: [noteId],
          limit: 1,
        );
        if (currentRows.isEmpty ||
            !mapEquals(
              Map<String, Object?>.from(currentRows.single),
              expectedRow,
            )) {
          throw const NoteEditorBaseChanged();
        }
        final updated = await transaction.update(
          model,
          row,
          where: 'id = ?',
          whereArgs: [noteId],
        );
        if (updated != 1) {
          throw StateError('The locked note could not be persisted');
        }
      }

      await SyncTrackStore.queueInTransaction(
        transaction: transaction,
        table: NoteSyncTrack.model,
        localId: noteId,
        action: SyncAction.upload.name,
      );

      for (final replacement in replacements) {
        final oldPath = replacement.oldPath;
        if (oldPath == null ||
            oldPath.isEmpty ||
            oldPath.startsWith('data:') ||
            oldPath.startsWith('http://') ||
            oldPath.startsWith('https://')) {
          continue;
        }
        await transaction.rawUpdate(
          '''
          UPDATE file_sync_track
          SET local_path = ?, content_hash = NULL
          WHERE note_id = ? AND local_path = ?
          ''',
          [replacement.newPath, noteId, oldPath],
        );
      }
    });
  }

  Future<void> unlock(String password) =>
      _enqueueMutation(() => _unlockWithinMutation(password));

  Future<void> _unlockWithinMutation(String password) async {
    if (!_locked || _unlocked) {
      return;
    }

    final protectedState = _ProtectedNoteUnlockState.capture(this);
    late final String decryptedContent;
    try {
      decryptedContent = await _decryptPinContent(content ?? '', password);
      if (decryptedContent.isEmpty && content != null && content!.isNotEmpty) {
        throw const NoteUnlockException('Decryption produced empty content');
      }
    } on FormatException {
      throw const NoteUnlockException('Incorrect PIN or corrupted note data');
    } on NoteUnlockException {
      rethrow;
    } catch (error) {
      throw NoteUnlockException('Failed to unlock note: $error');
    }

    if (!protectedState.matches(this) ||
        !protectedState.locked ||
        protectedState.unlocked) {
      throw const NoteUnlockException(
        'The protected note changed while it was being unlocked',
      );
    }

    // Publish the authenticated session without an asynchronous gap. From this
    // point onward any save sees both plaintext content and the PIN required to
    // protect its serialized copy.
    content = decryptedContent;
    _password = password;
    _unlocked = true;

    await _runPostUnlockBestEffort(password);
  }

  Future<void> _runPostUnlockBestEffort(String password) async {
    try {
      final override = unlockPostAuthenticationOverride;
      if (override != null) {
        await override(this, password);
        return;
      }

      var migrationResult = const LegacySketchMigrationResult(
        status: LegacySketchMigrationStatus.notNeeded,
      );
      if (id != null) {
        migrationResult = await _migrateLegacySketchesAfterUnlock(password);
      }

      try {
        await _repairExposedLockedAttachmentsAfterUnlock(password);
      } catch (error, stackTrace) {
        // Authentication succeeded, so do not deny note access merely because
        // an older exposed canonical file could not be replaced yet. The
        // originals and journal remain available for an idempotent retry.
        AppLogger.error(
          'Protected attachment repair was deferred for note $id',
          error,
          stackTrace,
        );
      }

      await SketchPreviewRepairService.repairAfterUnlock(this);
      if (migrationResult.shouldTriggerSync) {
        _triggerLegacyMigrationSyncBestEffort();
      }
    } catch (error, stackTrace) {
      AppLogger.error(
        'Post-unlock preparation was deferred for note $id',
        error,
        stackTrace,
      );
    }
  }

  Future<void> _repairExposedLockedAttachmentsAfterUnlock(
    String password,
  ) async {
    final noteId = id;
    if (noteId == null || !_locked || !_unlocked || _password != password) {
      return;
    }

    final operations =
        lockFileOperationsOverride ?? await NoteLockFileOperations.platform();
    if (!await _hasExposedCanonicalAttachment(operations)) return;

    final rows = await AppState.db.query(
      model,
      where: 'id = ?',
      whereArgs: [noteId],
      limit: 1,
    );
    if (rows.isEmpty) {
      throw const NoteUnlockException(
        'The authenticated note no longer exists locally',
      );
    }
    final expectedRow = Map<String, Object?>.from(rows.single);
    final stateFingerprint = _NoteLockStateFingerprint.capture(this);
    final workingAttachments = _deepCopyAttachments(attachments);
    final journal = NoteLockJournal(await AppState.prefs);
    final transactionService = NoteLockTransactionService(operations);
    NoteLockJournalRecord? activeRecord;
    var databaseCommitted = false;

    try {
      final preparation = await transactionService.prepare(
        noteId: noteId,
        attachments: workingAttachments,
        password: password,
        journal: journal,
      );
      activeRecord = preparation.journalRecord;
      preparation.apply(workingAttachments);

      final detached = Note(locked: true, attachments: workingAttachments);
      final attachmentsValue = await detached
          .serializeAttachmentsForLocalStorage();
      activeRecord = activeRecord.readyForCommit(attachmentsValue);
      await journal.put(activeRecord);

      if (!stateFingerprint.matches(this) ||
          !_locked ||
          !_unlocked ||
          _password != password) {
        throw const NoteUnlockException(
          'The note changed while its protected attachments were repaired',
        );
      }

      final proposedUpdatedAt = DateTime.now();
      await _commitProtectedAttachmentRepair(
        noteId: noteId,
        expectedRow: expectedRow,
        attachments: attachmentsValue,
        updatedAt: proposedUpdatedAt,
        replacements: activeRecord.replacements,
      );
      databaseCommitted = true;

      if (!_publishAttachments(attachments, workingAttachments)) {
        attachments = workingAttachments;
      }
      updatedAt = proposedUpdatedAt;
      notify('updated', false);
      final syncTrigger = protectedAttachmentRepairSyncTriggerOverride;
      unawaited(syncTrigger != null ? syncTrigger() : NoteSyncService().sync());
    } catch (_) {
      if (!databaseCommitted && activeRecord != null) {
        try {
          final retainedPaths =
              await NoteFileReferenceService.databaseReferencedLocalPaths(
                AppState.db,
              );
          final cleaned = await transactionService.cleanupStaged(
            activeRecord,
            retainedPaths: retainedPaths,
          );
          if (cleaned) await journal.remove(activeRecord.transactionId);
        } catch (cleanupError, cleanupStackTrace) {
          AppLogger.error(
            'Failed to safely clear staged attachment-repair files',
            cleanupError,
            cleanupStackTrace,
          );
        }
      }
      rethrow;
    }

    try {
      final retainedPaths =
          await NoteFileReferenceService.databaseReferencedLocalPaths(
            AppState.db,
          );
      final cleaned = await transactionService.cleanupOriginals(
        activeRecord,
        retainedPaths: retainedPaths,
      );
      if (cleaned) await journal.remove(activeRecord.transactionId);
    } catch (error, stackTrace) {
      AppLogger.error(
        'Protected attachment repair committed; cleanup will retry at startup',
        error,
        stackTrace,
      );
    }
  }

  Future<bool> _hasExposedCanonicalAttachment(
    NoteLockFileOperations operations,
  ) async {
    final sourcePaths = <String>{};
    for (final attachment in attachments) {
      switch (attachment.type) {
        case AttachmentType.image:
          sourcePaths.add(attachment.image!.src);
        case AttachmentType.audio:
          sourcePaths.add(attachment.recording!.src);
        case AttachmentType.sketch:
          final sketch = attachment.sketch!;
          if (sketch.backgroundImage?.isNotEmpty ?? false) {
            sourcePaths.add(sketch.backgroundImage!);
          }
          if (sketch.previewImage?.isNotEmpty ?? false) {
            sourcePaths.add(sketch.previewImage!);
          }
          if (sketch.strokesFilePath?.isNotEmpty ?? false) {
            sourcePaths.add(sketch.strokesFilePath!);
          }
      }
    }

    for (final sourcePath in sourcePaths) {
      if (sourcePath.isEmpty ||
          sourcePath.startsWith('http://') ||
          sourcePath.startsWith('https://')) {
        continue;
      }
      // Inline sources are readable attachment bytes stored directly inside the
      // note row. Even when those bytes already carry an ENCP header, moving
      // them to a canonical protected file removes the payload from SQLite.
      if (sourcePath.startsWith('data:')) return true;
      final resolvedPath = await operations.resolve(sourcePath);
      if (!await operations.exists(resolvedPath)) continue;
      if (!isBytesPasswordEncrypted(await operations.read(resolvedPath))) {
        return true;
      }
    }
    return false;
  }

  Future<void> _commitProtectedAttachmentRepair({
    required int noteId,
    required Map<String, Object?> expectedRow,
    required String attachments,
    required DateTime updatedAt,
    required List<NoteLockFileReplacement> replacements,
  }) async {
    await AppState.db.transaction((transaction) async {
      final currentRows = await transaction.query(
        model,
        where: 'id = ?',
        whereArgs: [noteId],
        limit: 1,
      );
      if (currentRows.isEmpty ||
          !mapEquals(
            Map<String, Object?>.from(currentRows.single),
            expectedRow,
          )) {
        throw StateError(
          'The note changed while its protected attachments were repaired',
        );
      }

      final updated = await transaction.update(
        model,
        {'attachments': attachments, 'updated_at': updatedAt.toIso8601String()},
        where: 'id = ?',
        whereArgs: [noteId],
      );
      if (updated != 1) {
        throw StateError('Protected attachment repair was not persisted');
      }

      for (final replacement in replacements) {
        final oldPath = replacement.oldPath;
        if (oldPath == null ||
            oldPath.isEmpty ||
            oldPath.startsWith('data:') ||
            oldPath.startsWith('http://') ||
            oldPath.startsWith('https://')) {
          continue;
        }
        await transaction.rawUpdate(
          '''
          UPDATE file_sync_track
          SET local_path = ?, content_hash = NULL
          WHERE note_id = ? AND local_path = ?
          ''',
          [replacement.newPath, noteId, oldPath],
        );
      }

      final syncRows = await transaction.query(
        NoteSyncTrack.model,
        where: 'local_id = ?',
        whereArgs: [noteId],
        limit: 1,
      );
      final syncTime = DateTime.now().toIso8601String();
      if (syncRows.isEmpty) {
        await transaction.insert(NoteSyncTrack.model, {
          'local_id': noteId,
          'action': SyncAction.upload.name,
          'status': SyncStatus.pending.name,
          'created_at': syncTime,
          'updated_at': syncTime,
        });
      } else if (syncRows.single['action'] != SyncAction.delete.name) {
        await transaction.update(
          NoteSyncTrack.model,
          {
            'action': SyncAction.upload.name,
            'status': SyncStatus.pending.name,
            'updated_at': syncTime,
          },
          where: 'id = ?',
          whereArgs: [syncRows.single['id']],
        );
      }
    });
  }

  Future<LegacySketchMigrationResult> _migrateLegacySketchesAfterUnlock(
    String password,
  ) async {
    try {
      final operations =
          lockFileOperationsOverride ?? await NoteLockFileOperations.platform();
      final migrationResult = await LegacySketchMigrationService(
        database: AppState.db,
        operations: operations,
        journal: LegacySketchMigrationJournal(await AppState.prefs),
        localMetadataDecryptor: localSketchMetadataDecryptOverride,
      ).migrate(noteId: id!, password: password);
      migrationResult.applyTo(this);
      return migrationResult;
    } catch (error, stackTrace) {
      AppLogger.error(
        'Legacy sketch migration was deferred for note $id',
        error,
        stackTrace,
      );
      for (final sketch in sketches.where(
        (candidate) =>
            candidate.hasEncryptedStrokes || candidate.hasEncryptedMetadata,
      )) {
        sketch.markLegacyMigrationFailed(
          'Legacy drawing conversion was deferred',
        );
      }
      return const LegacySketchMigrationResult(
        status: LegacySketchMigrationStatus.deferred,
      );
    }
  }

  void _triggerLegacyMigrationSyncBestEffort() {
    try {
      notify('updated', false);
      final sync = legacyMigrationSyncTriggerOverride;
      final syncFuture = sync != null ? sync() : NoteSyncService().sync();
      unawaited(
        syncFuture.catchError((Object error, StackTrace stackTrace) {
          AppLogger.error(
            'Failed to trigger sync after legacy sketch migration for note $id',
            error,
            stackTrace,
          );
        }),
      );
    } catch (error, stackTrace) {
      AppLogger.error(
        'Failed to schedule sync after legacy sketch migration for note $id',
        error,
        stackTrace,
      );
    }
  }

  Future<void> removeLock(String password) =>
      _enqueueMutation(() => _removeLockWithinMutation(password));

  Future<void> _removeLockWithinMutation(String password) async {
    if (!_locked) return;
    if (password.isEmpty) {
      throw const NoteLockRemovalException(
        'A PIN is required to remove the note lock',
      );
    }
    final noteId = id;
    if (noteId == null) {
      throw const NoteLockRemovalException(
        'The note must be saved before its lock can be removed',
      );
    }

    late final String plaintextContent;
    if (_unlocked) {
      final cachedPassword = _password;
      if (cachedPassword == null || cachedPassword.isEmpty) {
        throw const NoteLockRemovalException(
          'The unlocked note has no authenticated PIN',
        );
      }
      if (cachedPassword != password) {
        throw const NoteLockRemovalException('Incorrect PIN');
      }
      plaintextContent = content ?? '';
    } else {
      try {
        plaintextContent = await decrypt(content ?? '', password);
      } catch (error) {
        throw NoteLockRemovalException('Incorrect PIN', error);
      }
    }

    if (sketches.any((sketch) => sketch.requiresLegacyMigration)) {
      try {
        final operations =
            lockFileOperationsOverride ??
            await NoteLockFileOperations.platform();
        final migration = await LegacySketchMigrationService(
          database: AppState.db,
          operations: operations,
          journal: LegacySketchMigrationJournal(await AppState.prefs),
          localMetadataDecryptor: localSketchMetadataDecryptOverride,
        ).migrate(noteId: noteId, password: password);
        migration.applyTo(this);
        if (migration.shouldTriggerSync) {
          notify('updated', false);
          final sync = legacyMigrationSyncTriggerOverride;
          if (sync != null) {
            unawaited(sync());
          } else {
            unawaited(NoteSyncService().sync());
          }
        }
      } catch (error) {
        throw NoteLockRemovalException(
          'The protected legacy drawing could not be recovered',
          error,
        );
      }
    }
    if (sketches.any((sketch) => sketch.requiresLegacyMigration)) {
      throw const NoteLockRemovalException(
        'The lock cannot be removed until the protected legacy drawing is recovered',
      );
    }

    late final Map<String, Object?> expectedRow;
    try {
      final rows = await AppState.db.query(
        model,
        where: 'id = ?',
        whereArgs: [noteId],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw const NoteLockRemovalException(
          'The note no longer exists locally; reload it before removing the lock',
        );
      }
      expectedRow = Map<String, Object?>.from(rows.single);
      if (!_isStoredLocked(expectedRow)) {
        throw const NoteLockRemovalException(
          'The lock was removed elsewhere; reload the note',
        );
      }
      final stored = await Note.fromJsonAsync(expectedRow, strict: true);
      if (await _decryptPinContent(stored.content ?? '', password) !=
              plaintextContent ||
          stored.title != (title ?? '') ||
          _differentIdentity(expectedRow)) {
        throw const NoteLockRemovalException(
          'The protected note changed before lock removal',
        );
      }
      _copyMetadataFrom(
        stored,
        attachments: _storedAttachments != stored._storedAttachments,
      );
    } on NoteLockRemovalException {
      rethrow;
    } catch (error) {
      throw NoteLockRemovalException(
        'Unable to read the note before removing its lock',
        error,
      );
    }

    final stateFingerprint = _NoteLockStateFingerprint.capture(this);
    late final NoteLockFileOperations operations;
    late final NoteLockRemovalJournal journal;
    try {
      operations =
          lockFileOperationsOverride ?? await NoteLockFileOperations.platform();
      journal = NoteLockRemovalJournal(await AppState.prefs);
    } catch (error) {
      throw NoteLockRemovalException(
        'Unable to initialize lock-removal storage',
        error,
      );
    }

    final transactionService = NoteLockRemovalTransactionService(operations);
    NoteLockRemovalJournalRecord? activeRecord;
    var databaseCommitted = false;

    try {
      final workingAttachments = _deepCopyAttachments(attachments);
      final preparation = await transactionService.prepare(
        noteId: noteId,
        attachments: workingAttachments,
        password: password,
        journal: journal,
      );
      activeRecord = preparation.journalRecord;
      preparation.apply(workingAttachments);

      final now = DateTime.now();
      final proposedUpdatedAt = updatedAt != null && !now.isAfter(updatedAt!)
          ? updatedAt!.add(const Duration(microseconds: 1))
          : now;
      final identity = _identityFor(expectedRow);
      final detached = Note(
        id: noteId,
        syncId: identity,
        title: title,
        labels: labels,
        content: plaintextContent,
        reminder: reminder,
        plainText: plainText,
        createdAt: createdAt,
        updatedAt: proposedUpdatedAt,
        locked: false,
        pinned: pinned,
        trashed: trashed,
        archived: archived,
        readOnly: readOnly,
        completed: completed,
        color: color,
        attachments: workingAttachments,
      );
      final row = await detached.toJsonAsync();
      row['id'] = noteId;
      activeRecord = activeRecord.readyForCommit(row['attachments'] as String);
      await journal.put(activeRecord);

      await lockRemovalBeforeCommitOverride?.call(this);
      if (!stateFingerprint.matches(this)) {
        throw StateError(
          'The note changed in memory while its lock was being removed',
        );
      }

      await _commitLockRemovalTransaction(
        noteId: noteId,
        row: row,
        expectedRow: expectedRow,
        replacements: activeRecord.replacements,
      );
      databaseCommitted = true;

      syncId = identity;
      _storedAttachments = row['attachments'] as String;
      if (!_publishAttachments(attachments, workingAttachments)) {
        attachments = workingAttachments;
      }
      content = plaintextContent;
      plainText = detached.plainText;
      _locked = false;
      _unlocked = false;
      _password = null;
      updatedAt = proposedUpdatedAt;
    } catch (error, stackTrace) {
      if (!databaseCommitted && activeRecord != null) {
        try {
          final retainedPaths =
              await NoteFileReferenceService.databaseReferencedLocalPaths(
                AppState.db,
              );
          final cleaned = await transactionService.cleanupStaged(
            activeRecord,
            retainedPaths: retainedPaths,
          );
          if (cleaned) {
            await journal.remove(activeRecord.transactionId);
          }
        } catch (cleanupError, cleanupStackTrace) {
          AppLogger.error(
            'Failed to safely clear rolled-back lock-removal files',
            cleanupError,
            cleanupStackTrace,
          );
        }
      }
      AppLogger.error('Error removing note lock', error, stackTrace);
      if (error is NoteLockRemovalException) rethrow;
      throw NoteLockRemovalException('Failed to remove note lock', error);
    }

    final committedNotifier = lockRemovalCommittedNotifierOverride;
    if (committedNotifier != null) {
      committedNotifier(this);
    } else {
      notify('updated', false);
      unawaited(NoteSyncService().sync());
    }

    try {
      final retainedPaths =
          await NoteFileReferenceService.databaseReferencedLocalPaths(
            AppState.db,
          );
      final cleaned = await transactionService.cleanupOriginals(
        activeRecord,
        retainedPaths: retainedPaths,
      );
      if (cleaned) {
        await journal.remove(activeRecord.transactionId);
      }
    } catch (error, stackTrace) {
      AppLogger.error(
        'Note lock removed; original-file cleanup will retry at startup',
        error,
        stackTrace,
      );
    }
  }

  Future<void> _commitLockRemovalTransaction({
    required int noteId,
    required Map<String, Object?> row,
    required Map<String, Object?> expectedRow,
    required List<NoteLockFileReplacement> replacements,
  }) async {
    await AppState.db.transaction((transaction) async {
      final currentRows = await transaction.query(
        model,
        where: 'id = ?',
        whereArgs: [noteId],
        limit: 1,
      );
      if (currentRows.isEmpty ||
          !mapEquals(
            Map<String, Object?>.from(currentRows.single),
            expectedRow,
          )) {
        throw StateError(
          'The note changed while its lock was being removed; reload and retry',
        );
      }
      final updated = await transaction.update(
        model,
        row,
        where: 'id = ?',
        whereArgs: [noteId],
      );
      if (updated != 1) {
        throw StateError('The unlocked note could not be persisted');
      }

      for (final replacement in replacements) {
        final oldPath = replacement.oldPath;
        if (oldPath == null ||
            oldPath.isEmpty ||
            oldPath.startsWith('data:') ||
            oldPath.startsWith('http://') ||
            oldPath.startsWith('https://')) {
          continue;
        }
        await transaction.rawUpdate(
          '''
          UPDATE file_sync_track
          SET local_path = ?, content_hash = NULL
          WHERE note_id = ? AND local_path = ?
          ''',
          [replacement.newPath, noteId, oldPath],
        );
      }

      final syncRows = await transaction.query(
        NoteSyncTrack.model,
        where: 'local_id = ?',
        whereArgs: [noteId],
        limit: 1,
      );
      final syncTime = DateTime.now().toIso8601String();
      if (syncRows.isEmpty) {
        await transaction.insert(NoteSyncTrack.model, {
          'local_id': noteId,
          'action': SyncAction.upload.name,
          'status': SyncStatus.pending.name,
          'created_at': syncTime,
          'updated_at': syncTime,
        });
      } else if (syncRows.single['action'] != SyncAction.delete.name) {
        await transaction.update(
          NoteSyncTrack.model,
          {
            'action': SyncAction.upload.name,
            'status': SyncStatus.pending.name,
            'updated_at': syncTime,
          },
          where: 'id = ?',
          whereArgs: [syncRows.single['id']],
        );
      }
    });
  }

  Future<void> _migrateSketchesToStrokesFiles({
    bool rewriteLoadedStrokes = false,
  }) async {
    final fs = await fileSystem();

    for (final attachment in attachments) {
      if (attachment.type != AttachmentType.sketch) continue;

      final sketch = attachment.sketch;
      if (sketch == null) continue;

      // The one-time converter owns this ciphertext. A normal save may
      // preserve it, but must never reinterpret it as an empty drawing.
      if (sketch.requiresLegacyMigration) continue;

      // Normal saves only migrate missing files. Locking also flushes loaded
      // strokes so clearing memory can never discard a newer drawing state.
      if (sketch.hasStrokesFile &&
          (!rewriteLoadedStrokes || sketch.strokes.isEmpty)) {
        continue;
      }

      final strokesFilePath = sketch.hasStrokesFile
          ? sketch.strokesFilePath!
          : path.join(await fs.documentDir, '${Uuid().v4()}.json');

      final strokesJson = json.encode(sketch.toStrokesFileJson());
      await writeEncryptedBytes(
        strokesFilePath,
        Uint8List.fromList(utf8.encode(strokesJson)),
      );

      sketch.strokesFilePath = strokesFilePath;
      AppLogger.log('Migrated sketch to strokes file: $strokesFilePath');
    }
  }

  static void _clearSketchStrokes(List<NoteAttachment> targetAttachments) {
    for (final attachment in targetAttachments) {
      if (attachment.type != AttachmentType.sketch) continue;
      final sketch = attachment.sketch;
      if (sketch == null) continue;
      sketch.strokes = [];
      sketch.markStrokesUnhydrated();
      sketch.encryptedStrokes = null;
    }
  }

  /// Generates local-only privacy thumbnails from attachment files which are
  /// currently readable in plaintext.
  ///
  /// Callers must run this before password encryption or after successful PIN
  /// decryption. The returned value reports whether attachment metadata changed
  /// so repair flows can persist it with an attachment-only guarded update.
  Future<bool> generateMissingAttachmentThumbnails({
    Future<Uint8List> Function(String path)? readBytes,
  }) async {
    _requireCompleteNote();
    return _generateMissingAttachmentThumbnails(
      attachments,
      readBytes: readBytes,
    );
  }

  static Future<bool> _generateMissingAttachmentThumbnails(
    List<NoteAttachment> targetAttachments, {
    Future<Uint8List> Function(String path)? readBytes,
  }) async {
    final fs = await fileSystem();
    var changed = false;

    for (final attachment in targetAttachments) {
      try {
        if (attachment.type == AttachmentType.image) {
          final image = attachment.image;
          if (image == null || image.blurredThumbnail != null) continue;

          final path = image.src;
          if (path.isEmpty || !await fs.exists(path)) continue;

          final data = await (readBytes ?? readEncryptedBytes)(path);
          final thumbnail = await ThumbnailGenerator.generateFromBytes(data);
          if (thumbnail != null) {
            image.blurredThumbnail = thumbnail;
            changed = true;
            AppLogger.log('Generated thumbnail for image: $path');
          }
        } else if (attachment.type == AttachmentType.sketch) {
          final sketch = attachment.sketch;
          if (sketch == null || sketch.blurredThumbnail != null) continue;

          final path = sketch.previewImage;
          if (path == null || path.isEmpty || !await fs.exists(path)) continue;

          final data = await (readBytes ?? readEncryptedBytes)(path);
          final thumbnail = await ThumbnailGenerator.generateFromBytes(data);
          if (thumbnail != null) {
            sketch.blurredThumbnail = thumbnail;
            changed = true;
            AppLogger.log('Generated thumbnail for sketch: $path');
          }
        }
      } catch (e) {
        AppLogger.error('Error generating thumbnail', e);
      }
    }

    return changed;
  }

  List<String> _getAttachmentPaths(NoteAttachment attachment) {
    switch (attachment.type) {
      case AttachmentType.image:
        final src = attachment.image?.src;
        return src != null ? [src] : [];
      case AttachmentType.sketch:
        final paths = <String>[];
        if (attachment.sketch?.previewImage != null) {
          paths.add(attachment.sketch!.previewImage!);
        }
        if (attachment.sketch?.backgroundImage != null) {
          paths.add(attachment.sketch!.backgroundImage!);
        }
        if (attachment.sketch?.strokesFilePath != null) {
          paths.add(attachment.sketch!.strokesFilePath!);
        }
        return paths;
      case AttachmentType.audio:
        final src = attachment.recording?.src;
        return src != null ? [src] : [];
    }
  }

  Future<void> addImage(NoteImage image) => _enqueueMutation(() async {
    if (hasImage(image)) return;
    await _commitNewFileAttachment(
      sourcePath: image.src,
      buildAttachment: (committedPath) => NoteAttachment.image(
        NoteImage(
          src: committedPath,
          size: image.size,
          index: image.index,
          aspectRatio: image.aspectRatio,
          lastModified: image.lastModified,
          blurredThumbnail: image.blurredThumbnail,
        ),
      ),
      publishCommittedPath: (committedPath, attachment) {
        image.src = committedPath;
        attachment.image = image;
      },
    );
  });

  Future<void> _commitNewFileAttachment({
    required String sourcePath,
    required NoteAttachment Function(String committedPath) buildAttachment,
    required void Function(String committedPath, NoteAttachment attachment)
    publishCommittedPath,
  }) async {
    PreparedNewAttachmentFile? prepared;
    NewAttachmentTransactionService? transactionService;
    NoteAttachment? pendingAttachment;
    var databaseCommitted = false;
    var committedPath = sourcePath;

    try {
      if (_locked) {
        if (!_unlocked || _password == null || _password!.isEmpty) {
          throw const NoteAttachmentCommitException(
            NoteAttachmentCommitFailure.authentication,
            'Unlock the note before adding an attachment',
          );
        }
        final operations =
            lockFileOperationsOverride ??
            await NoteLockFileOperations.platform();
        final journal =
            newAttachmentJournalOverride ??
            NewAttachmentTransactionJournal(await AppState.prefs);
        transactionService = NewAttachmentTransactionService(
          operations: operations,
          journal: journal,
        );
        prepared = await transactionService.prepare(
          sourcePath: sourcePath,
          readForSession: newAttachmentReadOverride ?? readAttachmentForSession,
          writeForSession:
              newAttachmentWriteOverride ?? writeAttachmentForSession,
        );
        committedPath = prepared.stagedPath;
      }

      final base = await _attachmentBase();
      final attachment = buildAttachment(committedPath);
      pendingAttachment = attachment;
      attachments.add(attachment);
      final result = await _saveAttachments(base);
      if (result < 0) {
        attachments.remove(attachment);
        throw const NoteAttachmentCommitException(
          NoteAttachmentCommitFailure.persistence,
          'The attachment could not be saved',
        );
      }

      databaseCommitted = true;
      publishCommittedPath(committedPath, attachment);
      pendingAttachment = null;

      if (prepared != null && transactionService != null) {
        try {
          final cleaned = await transactionService.finishCommitted(
            prepared,
            AppState.db,
          );
          if (!cleaned) {
            AppLogger.log(
              'Attachment committed; source cleanup deferred to startup',
            );
          }
        } catch (error, stackTrace) {
          // SQLite already owns the staged path. Retain the journal and let
          // startup recovery perform reference-safe cleanup.
          AppLogger.error(
            'Attachment committed but cleanup was deferred',
            error,
            stackTrace,
          );
        }
      }
    } catch (error, stackTrace) {
      if (databaseCommitted) {
        // SQLite already owns the attachment. Never roll back or invite a
        // duplicate retry after a post-commit in-memory/cleanup failure.
        AppLogger.error(
          'Attachment committed with deferred in-memory cleanup',
          error,
          stackTrace,
        );
        return;
      }
      if (pendingAttachment != null) {
        attachments.remove(pendingAttachment);
      }
      if (prepared != null && transactionService != null) {
        try {
          await transactionService.rollback(prepared);
        } catch (cleanupError, cleanupStackTrace) {
          AppLogger.error(
            'Failed to roll back staged attachment files',
            cleanupError,
            cleanupStackTrace,
          );
        }
      }
      if (error is NoteAttachmentCommitException) rethrow;
      final failure = switch (error) {
        NewAttachmentPreparationException(
          failure: NewAttachmentPreparationFailure.sourceUnavailable,
        ) =>
          NoteAttachmentCommitFailure.sourceUnavailable,
        NewAttachmentPreparationException(
          failure: NewAttachmentPreparationFailure.verification,
        ) =>
          NoteAttachmentCommitFailure.verification,
        NewAttachmentPreparationException() =>
          NoteAttachmentCommitFailure.protection,
        _ => NoteAttachmentCommitFailure.persistence,
      };
      AppLogger.error('Failed to commit a new attachment', error, stackTrace);
      throw NoteAttachmentCommitException(
        failure,
        'The attachment could not be added safely',
        error,
      );
    }
  }

  Future<void> _protectNewAttachment(NoteAttachment attachment) async {
    if (!_locked) return;

    final password = _password;
    if (password == null || password.isEmpty) {
      throw const NoteRelockException(
        'Cannot add an attachment to a locked note without its cached PIN',
      );
    }

    for (final path in _getAttachmentPaths(attachment)) {
      await _encryptSingleAttachment(path, password);
    }
  }

  /// Encrypts a single attachment file with the note's password.
  Future<void> _encryptSingleAttachment(String? path, String password) async {
    if (path == null || path.isEmpty) {
      throw const NoteRelockException(
        'A protected attachment is missing its local source path',
      );
    }

    final fs = await fileSystem();
    if (!await fs.exists(path)) {
      throw NoteRelockException(
        'A protected attachment source is unavailable locally',
        path,
      );
    }

    try {
      final data = await readEncryptedBytes(path);
      if (isBytesPasswordEncrypted(data)) return; // Already encrypted

      final encrypted = await encryptBytesWithPassword(data, password);
      await writeEncryptedBytes(path, encrypted);
      AppLogger.log('Encrypted new attachment: $path');
    } catch (error, stackTrace) {
      AppLogger.error('Error encrypting new attachment', error, stackTrace);
      throw NoteRelockException('Failed to protect a new attachment', error);
    }
  }

  /// Add an image directly without saving (for batch operations)
  void addImageDirectly(NoteImage image) {
    if (hasImage(image)) {
      return;
    }
    attachments.add(NoteAttachment.image(image));
  }

  /// Add an attachment directly without saving (for batch operations)
  void addAttachmentDirectly(NoteAttachment attachment) {
    attachments.add(attachment);
  }

  bool hasImage(NoteImage image) {
    return attachments.any(
      (attachment) =>
          attachment.type == AttachmentType.image && attachment.image == image,
    );
  }

  Future<Map<String, Object?>?> _attachmentBase() async {
    if (id == null) return null;
    final rows = await AppState.db.query(
      model,
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty ||
        _differentIdentity(rows.single) ||
        _isStoredLocked(rows.single) != _locked) {
      throw const NoteEditorBaseChanged();
    }
    final row = rows.single;
    final stored = await Note.fromJsonAsync(
      Map<String, dynamic>.from(row),
      strict: true,
    );
    if (_locked) {
      if (!_unlocked || _password == null) throw const NoteEditorBaseChanged();
      content = await _decryptPinContent(stored.content ?? '', _password!);
    } else {
      content = stored.content;
      plainText = stored.plainText;
    }
    title = stored.title;
    syncId = stored.syncId ?? syncId;
    _copyMetadataFrom(
      stored,
      attachments: _storedAttachments != row['attachments'],
    );
    return row;
  }

  Future<int> _saveAttachments(
    Map<String, Object?>? base, [
    bool trackSync = true,
  ]) => _saveWithinMutation(
    trackSync,
    ModelChangeOrigin.local,
    base,
    base == null
        ? const {}
        : (base.keys.toSet()
            ..removeAll(['attachments', 'updated_at', 'sync_id'])),
  );

  Future<NoteAttachment> _removeAttachment(
    NoteAttachment attachment,
    Map<String, Object?>? base,
  ) async {
    final index = attachments.indexOf(attachment);
    attachments.removeAt(index);
    try {
      if (await _saveAttachments(base) < 0) {
        if (attachment.type == AttachmentType.sketch) {
          throw const NoteSketchSaveException('Failed to delete the sketch');
        }
        throw StateError('Failed to delete attachment');
      }
    } catch (_) {
      attachments.insert(index, attachment);
      rethrow;
    }
    return attachment;
  }

  Future<NoteAttachment> removeImage(NoteImage image) =>
      _enqueueMutation(() async {
        final base = await _attachmentBase();
        if (!hasImage(image)) {
          throw Exception("Image not found in note attachments");
        }

        final removed = attachments.firstWhere(
          (attachment) =>
              attachment.type == AttachmentType.image &&
              attachment.image == image,
        );
        return _removeAttachment(removed, base);
      });

  Future<void> addSketch(SketchData sketch) => _enqueueMutation(() async {
    final base = await _attachmentBase();
    if (hasSketch(sketch)) return;

    final previewImageSrc = sketch.previewImage ?? '';
    if (previewImageSrc.isEmpty) {
      snackbar(currentAppLocalizations().failedToSaveSketch, Colors.red);
      AppLogger.error('Error adding sketch to note: no preview image');
      return;
    }

    final attachment = NoteAttachment.sketch(sketch);
    attachments.add(attachment);
    try {
      // A sketch without a strokes file is migrated before protection so a
      // post-lock edit can never publish an unprotected source path.
      if (_locked && !sketch.hasStrokesFile) {
        await _migrateSketchesToStrokesFiles();
      }
      await _protectNewAttachment(attachment);
      if (await _saveAttachments(base) < 0) {
        throw const NoteSketchSaveException('Failed to save sketch');
      }
    } catch (_) {
      attachments.remove(attachment);
      rethrow;
    }
  });

  bool hasSketch(SketchData sketch) {
    return attachments.any(
      (attachment) =>
          attachment.type == AttachmentType.sketch &&
          attachment.sketch == sketch,
    );
  }

  Future<NoteAttachment> removeSketch(SketchData sketch) async {
    final removed = await removeSketchIfCurrent(sketch, () async => true);
    if (removed == null) throw const NoteEditorBaseChanged();
    return removed;
  }

  Future<NoteAttachment?> removeSketchIfCurrent(
    SketchData sketch,
    Future<bool> Function() isCurrent,
  ) => _enqueueMutation(() async {
    final base = await _attachmentBase();
    if (!hasSketch(sketch) || !await isCurrent()) return null;
    final attachment = attachments.firstWhere(
      (item) => identical(item.sketch, sketch),
    );
    await _removeAttachment(attachment, base);
    await _retireSketchFiles(sketch);
    return attachment;
  });

  // Other notes, such as a recovery copy or a duplicate, can share these files,
  // and open pages may still read them. Startup cleanup deletes them once no
  // stored note refers to them.
  Future<void> _retireSketchFiles(SketchData sketch) async {
    try {
      final journal = PendingAttachmentSourceCleanupJournal(
        await AppState.prefs,
      );
      for (final file in {
        sketch.previewImage,
        sketch.strokesFilePath,
        sketch.backgroundImage,
      }) {
        if (file == null || file.isEmpty || file.startsWith('http')) continue;
        await journal.put(
          PendingAttachmentSourceCleanupRecord(
            cleanupId: file,
            sourcePath: file,
          ),
        );
      }
    } catch (error, stackTrace) {
      AppLogger.error('Sketch files kept for later cleanup', error, stackTrace);
    }
  }

  Future<void> addRecording(NoteRecording recording) =>
      _enqueueMutation(() async {
        if (hasRecording(recording.src)) return;
        await _commitNewFileAttachment(
          sourcePath: recording.src,
          buildAttachment: (committedPath) => NoteAttachment.audio(
            NoteRecording(
              src: committedPath,
              title: recording.title,
              length: recording.length,
              transcript: recording.transcript,
            ),
          ),
          publishCommittedPath: (committedPath, attachment) {
            recording.src = committedPath;
            attachment.recording = recording;
          },
        );
      });

  Future<void> updateRecording(NoteRecording recording) =>
      _enqueueMutation(() async {
        final held = attachments
            .where((item) => item.recording?.src == recording.src)
            .firstOrNull;
        if (held == null) return;
        final title = recording.title;
        final transcript = recording.transcript;
        final rename = held.recording!.title != title;
        final transcribe = held.recording!.transcript != transcript;
        final base = await _attachmentBase();
        final target = attachments.contains(held)
            ? held.recording
            : recordings.where((item) => item.src == recording.src).firstOrNull;
        if (target == null) throw const NoteEditorBaseChanged();
        final previousTitle = target.title;
        final previousTranscript = target.transcript;
        if (rename) target.title = title;
        if (transcribe) target.transcript = transcript;
        try {
          if (await _saveAttachments(base) < 0) {
            throw const NoteEditorBaseChanged();
          }
        } catch (_) {
          target.title = previousTitle;
          target.transcript = previousTranscript;
          rethrow;
        }
      });

  bool hasRecording(String src) {
    return attachments.any(
      (attachment) =>
          attachment.type == AttachmentType.audio &&
          attachment.recording!.src == src,
    );
  }

  Future<NoteAttachment> removeRecording(String src) =>
      _enqueueMutation(() async {
        final base = await _attachmentBase();
        if (!hasRecording(src)) {
          throw Exception("Audio recording not found in note attachments");
        }

        final removed = attachments.firstWhere(
          (attachment) =>
              attachment.type == AttachmentType.audio &&
              attachment.recording!.src == src,
        );
        return _removeAttachment(removed, base);
      });

  Future<int> done() async {
    // Check if this is a repeating reminder
    if (reminder != null && reminder!.isRepeating) {
      // Schedule the next occurrence
      final currentReminder = reminder!;
      final nextReminder = currentReminder.getNextOccurrence();
      if (nextReminder != null) {
        final next = nextReminder.copyWith(
          revision: currentReminder.revision + 1,
        );
        final rowId = await updateMetadata((note) {
          note.reminder = next;
          note.completed = false;
        });
        if (rowId >= 0) await ReminderCoordinator.instance.schedule(this);
        return rowId;
      }
    }

    // Non-repeating reminder: mark as completed
    final rowId = await updateMetadata((note) => note.completed = true);
    if (rowId >= 0 && id != null) {
      await ReminderCoordinator.instance.cancel(id!);
    }
    return rowId;
  }

  /// Delete the reminder from this note entirely
  Future<int> deleteReminder() async {
    final previousReminder = reminder;
    final previousCompleted = completed;
    final rowId = await updateMetadata((note) {
      note.reminder = null;
      note.completed = false;
    });
    if (rowId < 0) {
      reminder = previousReminder;
      completed = previousCompleted;
      return rowId;
    }
    if (id != null) await ReminderCoordinator.instance.cancel(id!);
    return rowId;
  }

  Future<int> setContent(String newContent, String newPlainText) =>
      _enqueueMutation(() async {
        if (_locked &&
            (!_unlocked || _password == null || _password!.isEmpty)) {
          throw const NoteRelockException(
            'Cannot edit a locked note without an authenticated PIN session',
          );
        }
        content = newContent;
        plainText = newPlainText;
        return _saveWithinMutation();
      });

  /// Persists one immutable editor snapshot as a single model mutation.
  ///
  /// When a lock command is already queued, this operation runs afterward and
  /// uses the cached PIN to serialize the newer edit as protected content.
  Future<int> saveEditorSnapshot({
    required String title,
    required String content,
    required String plainText,
    bool trackSync = true,
    String? expectedStoredContent,
  }) => _enqueueMutation(() async {
    if (_locked) {
      if (!_unlocked || _password == null || _password!.isEmpty) {
        throw const NoteRelockException(
          'Cannot edit a locked note without an authenticated PIN session',
        );
      }
    }
    Map<String, Object?>? expectedRow;
    if (expectedStoredContent != null && id != null) {
      final stored = await _readStoredEditorState();
      if (stored == null) {
        final present = await AppState.db.query(
          model,
          columns: ['id'],
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        if (present.isNotEmpty) throw const NoteEditorBaseChanged();
      } else {
        if (stored.content != expectedStoredContent) {
          throw const NoteEditorBaseChanged();
        }
        expectedRow = stored.row;
        _copyMetadataFrom(
          await Note.fromJsonAsync(Map<String, dynamic>.from(stored.row)),
          attachments: true,
        );
      }
    }
    final previousTitle = this.title;
    final previousContent = this.content;
    final previousPlainText = this.plainText;
    this.title = title;
    this.content = content;
    this.plainText = plainText;
    try {
      return await _saveWithinMutation(
        trackSync,
        ModelChangeOrigin.local,
        expectedRow,
        _locked ? const {'attachments'} : const {},
      );
    } on NoteEditorBaseChanged {
      this.title = previousTitle;
      this.content = previousContent;
      this.plainText = previousPlainText;
      rethrow;
    }
  });

  /// Shows [change] at once and takes it back if it cannot be stored. A draft
  /// that has no row yet keeps it for its first save.
  Future<int> updateMetadata(void Function(Note note) change) async {
    final before = _metadata;
    change(this);
    final changed = _metadata;
    var result = -1;
    try {
      return result = await _storeMetadata(change);
    } finally {
      if (result < 0 && id != null) _undoMetadata(changed, before);
    }
  }

  _NoteMetadata get _metadata => (
    pinned: pinned,
    archived: archived,
    trashed: trashed,
    readOnly: readOnly,
    completed: completed,
    labels: labels,
    color: color,
    reminder: reminder,
  );

  // Fields that something else changed meanwhile keep their newer value.
  void _undoMetadata(_NoteMetadata changed, _NoteMetadata before) {
    if (pinned == changed.pinned) pinned = before.pinned;
    if (archived == changed.archived) archived = before.archived;
    if (trashed == changed.trashed) trashed = before.trashed;
    if (readOnly == changed.readOnly) readOnly = before.readOnly;
    if (completed == changed.completed) completed = before.completed;
    if (labels == changed.labels) labels = before.labels;
    if (color == changed.color) color = before.color;
    if (identical(reminder, changed.reminder)) reminder = before.reminder;
  }

  Future<int> _storeMetadata(void Function(Note note) change) {
    return _enqueueMutation(() async {
      for (var attempt = 0; ; attempt++) {
        final noteId = id;
        final rows = noteId == null
            ? const <Map<String, Object?>>[]
            : await AppState.db.query(
                model,
                where: 'id = ?',
                whereArgs: [noteId],
                limit: 1,
              );
        if (rows.isEmpty) return _saveWithinMutation();
        final row = rows.single;
        if (_differentIdentity(row)) return _rejectMetadata();
        final stored = await Note.fromJsonAsync(Map<String, dynamic>.from(row));
        final target = stored.locked == _locked ? this : stored;
        if (identical(target, this)) {
          _copyMetadataFrom(stored, attachments: true);
          if (!_locked) {
            title = stored.title;
            content = stored.content;
            plainText = stored.plainText;
          }
        }
        change(target);
        try {
          final result = await target._saveWithinMutation(
            true,
            ModelChangeOrigin.local,
            row,
            const {
              'title',
              'content',
              'plain_text',
              'attachments',
              'locked',
              'created_at',
            },
          );
          if (result >= 0 && !identical(target, this)) {
            _copyMetadataFrom(target, attachments: false);
          }
          return result;
        } on NoteEditorBaseChanged {
          if (attempt >= 4) return _rejectMetadata();
        }
      }
    });
  }

  // Failed writes already say so where they fail.
  int _rejectMetadata() {
    AppLogger.log('Note $id changed elsewhere; its metadata was not stored');
    snackbar(currentAppLocalizations().failedSaveNote, Colors.red);
    return -1;
  }

  Future<void> adoptStoredMetadata() => _enqueueMutation(() async {
    final noteId = id;
    if (noteId == null) return;
    final rows = await AppState.db.query(
      model,
      where: 'id = ?',
      whereArgs: [noteId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final stored = await Note.fromJsonAsync(
      Map<String, dynamic>.from(rows.single),
    );
    if (stored.locked != _locked || _differentIdentity(rows.single)) return;
    _copyMetadataFrom(stored, attachments: true);
  });

  Future<StoredNoteEditorState?> readStoredEditorState() =>
      _readStoredEditorState();

  Future<StoredNoteEditorState?> _readStoredEditorState() async {
    final noteId = id;
    if (noteId == null) return null;
    final rows = await AppState.db.query(
      model,
      where: 'id = ?',
      whereArgs: [noteId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    final storedLocked = row['locked'] == 1 || row['locked'] == true;
    if (storedLocked != _locked || _differentIdentity(row)) return null;
    try {
      final raw = row['content'] as String? ?? '';
      var plain = await LocalDataEncryption.instance.decryptString(raw);
      if (LocalDataEncryption.isEncrypted(raw) &&
          (plain.isEmpty || plain == raw)) {
        return null;
      }
      if (_locked) {
        final password = _password;
        if (!_unlocked || password == null || password.isEmpty) return null;
        plain = await _decryptPinContent(plain, password);
      }
      return StoredNoteEditorState(row['title'] as String?, plain, row);
    } catch (error) {
      AppLogger.log('Stored note $noteId content could not be read: $error');
      return null;
    }
  }

  /// Decrypts one password-protected attachment for the authenticated process
  /// session without changing the canonical attachment file.
  ///
  /// The optimistic session check prevents a decoder that outlives
  /// [clearPassword] or lock removal from publishing plaintext playback data.
  Future<Uint8List> decryptAttachmentForSession(
    Uint8List protectedBytes,
  ) async {
    if (!_locked || !_unlocked) {
      throw const NoteUnlockException(
        'The locked note has no authenticated session',
      );
    }
    final password = _password;
    if (password == null || password.isEmpty) {
      throw const NoteUnlockException(
        'The authenticated note session has no cached PIN',
      );
    }
    if (!isBytesPasswordEncrypted(protectedBytes)) {
      throw const NoteUnlockException(
        'The attachment is not password-protected',
      );
    }

    late final Uint8List plaintext;
    try {
      plaintext =
          await (pinAttachmentDecryptOverride ?? decryptBytesWithPassword)(
            protectedBytes,
            password,
          );
    } catch (error) {
      throw NoteUnlockException(
        'The protected attachment could not be decrypted: $error',
      );
    }

    if (!_locked || !_unlocked || _password != password) {
      throw const NoteUnlockException(
        'The authenticated note session ended during decryption',
      );
    }
    if (plaintext.isEmpty ||
        isBytesPasswordEncrypted(plaintext) ||
        LocalDataEncryption.isBytesEncrypted(plaintext)) {
      throw const NoteUnlockException(
        'The protected attachment failed decryption verification',
      );
    }
    return plaintext;
  }

  /// Reads a canonical attachment for the current authenticated session.
  ///
  /// Local at-rest encryption is removed first. PIN-protected bytes are then
  /// decrypted only in memory; the canonical file is never rewritten.
  Future<Uint8List> readAttachmentForSession(String filePath) async {
    if (filePath.isEmpty || filePath.startsWith('http')) {
      throw const NoteUnlockException(
        'A local attachment path is required for reading',
      );
    }
    if (_locked && (!_unlocked || _password == null || _password!.isEmpty)) {
      throw const NoteUnlockException(
        'The locked note has no authenticated session',
      );
    }

    final expectedPassword = _password;
    if (filePath.startsWith('data:')) {
      final decoded = _decodeInlineAttachment(filePath);
      if (_locked && (!_unlocked || _password != expectedPassword)) {
        throw const NoteUnlockException(
          'The authenticated note session ended while reading an attachment',
        );
      }
      if (!_locked || !isBytesPasswordEncrypted(decoded)) return decoded;
      return decryptAttachmentForSession(decoded);
    }
    final storedBytes = await readEncryptedBytes(filePath);
    if (!_locked) return storedBytes;

    if (!_unlocked || _password != expectedPassword) {
      throw const NoteUnlockException(
        'The authenticated note session ended while reading an attachment',
      );
    }
    if (!isBytesPasswordEncrypted(storedBytes)) {
      // Compatibility for sources exposed by the previous unlock behavior.
      // The authenticated protection repair replaces them with ENCP copies.
      return storedBytes;
    }
    return decryptAttachmentForSession(storedBytes);
  }

  static Uint8List _decodeInlineAttachment(String source) {
    final comma = source.indexOf(',');
    if (comma < 0) {
      throw const NoteUnlockException('Inline attachment data is invalid');
    }
    final metadata = source.substring(0, comma).toLowerCase();
    final payload = source.substring(comma + 1);
    try {
      if (metadata.endsWith(';base64')) {
        return base64Decode(payload);
      }
      return utf8.encode(Uri.decodeComponent(payload));
    } catch (error) {
      throw NoteUnlockException('Inline attachment data is invalid: $error');
    }
  }

  /// Writes attachment content without moving a locked source outside the PIN
  /// boundary. The caller keeps the plaintext only in its authenticated UI
  /// state; the canonical file remains password-protected on disk.
  Future<void> writeAttachmentForSession(
    String filePath,
    Uint8List plaintext,
  ) async {
    _requireCompleteNote();
    if (filePath.isEmpty || filePath.startsWith('http')) {
      throw const NoteRelockException(
        'A local attachment path is required for saving',
      );
    }
    if (plaintext.isEmpty || isBytesPasswordEncrypted(plaintext)) {
      throw const NoteRelockException(
        'Attachment plaintext is empty or already password-protected',
      );
    }
    if (!_locked) {
      await writeEncryptedBytes(filePath, plaintext);
      return;
    }
    if (!_unlocked) {
      throw const NoteRelockException(
        'Cannot save a locked attachment without an authenticated session',
      );
    }
    final password = _password;
    if (password == null || password.isEmpty) {
      throw const NoteRelockException(
        'The authenticated note session has no cached PIN',
      );
    }

    late final Uint8List protectedBytes;
    try {
      protectedBytes = await encryptBytesWithPassword(plaintext, password);
    } catch (error) {
      throw NoteRelockException('Failed to protect attachment changes', error);
    }
    if (!_locked || !_unlocked || _password != password) {
      throw const NoteRelockException(
        'The authenticated note session ended while saving an attachment',
      );
    }
    if (!isBytesPasswordEncrypted(protectedBytes)) {
      throw const NoteRelockException(
        'Attachment changes were not password-protected',
      );
    }
    await writeEncryptedBytes(filePath, protectedBytes);
  }

  Future<ReminderUpdateResult> setReminder(
    Reminder newReminder, {
    ReminderScheduleCallback? schedule,
  }) async {
    final nextRevision = (reminder?.revision ?? 0) + 1;
    final previousReminder = reminder;
    final previousCompleted = completed;
    final rowId = await updateMetadata((note) {
      note.reminder = newReminder.copyWith(
        revision: max(nextRevision, (note.reminder?.revision ?? 0) + 1),
      );
      note.completed = false;
    });
    if (rowId < 0) {
      reminder = previousReminder;
      completed = previousCompleted;
      return ReminderUpdateResult(rowId: rowId);
    }
    final savedReminder = reminder!;
    final delivery = await (schedule != null
        ? schedule(this)
        : ReminderCoordinator.instance.schedule(
            this,
            requestPermissions: true,
          ));
    return ReminderUpdateResult(
      rowId: rowId,
      savedReminder: savedReminder,
      delivery: delivery,
    );
  }

  /// Compatibility entry point retained for callers that previously requested
  /// alarm-only scheduling after sync or permission changes.
  Future<void> setAlarm() async {
    if (id == null || reminder == null || completed || trashed) return;
    await ReminderCoordinator.instance.schedule(this);
  }

  void _requireCompleteNote() {
    if (_metadataOnly) {
      throw StateError(
        'Cannot persist a metadata-only note; reload the complete note',
      );
    }
  }

  Future<T> _enqueueMutation<T>(Future<T> Function() action) {
    try {
      _requireCompleteNote();
    } catch (error, stackTrace) {
      return Future<T>.error(error, stackTrace);
    }
    final database = AppState.get('db') as Database?;
    final repairs = database == null
        ? null
        : AttachmentRepairCoordinator.instance.capture(database);
    return _mutationQueue.run(() {
      final noteId = id;
      if (noteId == null || repairs == null) return action();
      return repairs.run(noteId, () {
        repairs.reconcile(noteId, attachments);
        return action();
      });
    });
  }

  /// Runs a complete sketch file/model update in the same per-note ordering
  /// domain as [save], [lock], [unlock], and [removeLock].
  ///
  /// The callback must finish every required file write before publishing its
  /// attachment mutations. It must not call another queued [Note] method.
  Future<void> persistSketchMutation(
    Future<void> Function() mutation, {
    bool trackSync = true,
    void Function()? rollback,
  }) => _enqueueMutation(() async {
    if (_locked && (!_unlocked || _password == null || _password!.isEmpty)) {
      throw const NoteSketchSaveException(
        'Cannot save a locked sketch without an authenticated PIN session',
      );
    }
    final base = await _attachmentBase();
    final before = [...attachments];
    try {
      await mutation();
      if (await _saveAttachments(base, trackSync) < 0) {
        throw const NoteSketchSaveException('Failed to save the sketch');
      }
    } catch (_) {
      attachments = before;
      rollback?.call();
      rethrow;
    }
  });

  Future<int> save([
    bool trackSync = true,
    ModelChangeOrigin origin = ModelChangeOrigin.local,
  ]) => _enqueueMutation(() => _saveWithinMutation(trackSync, origin));

  Future<int> _persistLocalChange(
    Future<int> Function(Transaction transaction) write, {
    required bool trackSync,
    required SyncAction action,
  }) => AppState.db.transaction((transaction) async {
    requireCloudOperation();
    final result = await write(transaction);
    if (trackSync && id != null && result > 0) {
      await SyncTrackStore.queueInTransaction(
        transaction: transaction,
        table: NoteSyncTrack.model,
        localId: id!,
        action: action.name,
      );
    }
    return result;
  });

  void _notifyPersistedChange(
    String event,
    bool trackSync,
    ModelChangeOrigin origin,
  ) {
    requireCloudOperation();
    try {
      super.notifyWithOrigin(event, origin);
    } catch (error, stackTrace) {
      AppLogger.error('Notifying note listeners after save', error, stackTrace);
    }
    if (trackSync) {
      final trigger = syncTriggerOverride;
      try {
        if (trigger != null) {
          trigger();
        } else {
          unawaited(NoteSyncService().sync());
        }
      } catch (error, stackTrace) {
        AppLogger.error('Starting sync after note save', error, stackTrace);
      }
    }
  }

  Future<int> _saveWithinMutation([
    bool trackSync = true,
    ModelChangeOrigin origin = ModelChangeOrigin.local,
    Map<String, Object?>? expectedRow,
    Set<String> storedFields = const {},
  ]) async {
    final existingRows = id == null
        ? const <Map<String, Object?>>[]
        : await AppState.db.query(
            model,
            where: 'id = ?',
            whereArgs: [id],
            limit: 1,
          );
    final exists = existingRows.isNotEmpty;
    requireCloudOperation();
    if (expectedRow != null &&
        (!exists ||
            _isStoredLocked(expectedRow) != _locked ||
            !mapEquals(existingRows.single, expectedRow))) {
      throw const NoteEditorBaseChanged();
    }
    // Empty cloud notes are valid saved records; only discard unsaved drafts.
    if (isEmpty && !exists) return -1;
    if (trackSync && exists && _differentIdentity(existingRows.single)) {
      return -1;
    }
    syncId = _identityFor(
      expectedRow ?? (trackSync ? existingRows.firstOrNull : null),
    );

    // Migrate any old sketches to new strokes file format before saving. A
    // failed source write must prevent attachment metadata from being saved.
    try {
      if (!storedFields.contains('attachments')) {
        await _migrateSketchesToStrokesFiles();
      }
    } catch (error, stackTrace) {
      if (!cloudOperationIsCurrent()) rethrow;
      AppLogger.error(
        'Failed to persist sketch source data',
        error,
        stackTrace,
      );
      snackbar(currentAppLocalizations().failedSaveNote, Colors.red);
      return -1;
    }

    final previousUpdatedAt = updatedAt;

    // Only update timestamp for local changes, not when syncing from remote
    if (trackSync) {
      updatedAt = DateTime.now();
    }

    late final Map<String, dynamic> jsonObj;
    try {
      jsonObj = await toJsonAsync();
      if (expectedRow != null) {
        for (final field in storedFields) {
          jsonObj[field] = expectedRow[field];
        }
      }
    } catch (error, stackTrace) {
      if (!cloudOperationIsCurrent()) rethrow;
      updatedAt = previousUpdatedAt;
      AppLogger.error('Failed to serialize note safely', error, stackTrace);
      snackbar(currentAppLocalizations().failedSaveNote, Colors.red);
      return -1;
    }

    if (id != null) {
      if (exists) {
        try {
          // Decrypt/compare outside the transaction; recheck the exact source
          // row inside it before suppressing a write.
          final unchanged =
              trackSync && await _sameStoredNote(existingRows.single, jsonObj);
          final written = await _persistLocalChange(
            (transaction) async {
              if (expectedRow != null) {
                final rows = await transaction.query(
                  model,
                  where: 'id = ?',
                  whereArgs: [id],
                );
                if (rows.isEmpty || !mapEquals(rows.single, expectedRow)) {
                  throw const NoteEditorBaseChanged();
                }
              } else if (trackSync) {
                final rows = await transaction.query(
                  model,
                  columns: ['locked', 'sync_id'],
                  where: 'id = ?',
                  whereArgs: [id],
                );
                if (rows.isNotEmpty &&
                    (_isStoredLocked(rows.single) != _locked ||
                        _differentIdentity(rows.single))) {
                  throw const _NoteSourceChanged();
                }
              }
              if (unchanged) {
                final rows = await transaction.query(
                  model,
                  where: 'id = ?',
                  whereArgs: [id],
                );
                if (rows.isNotEmpty &&
                    mapEquals(rows.single, existingRows.single)) {
                  updatedAt = DateTime.tryParse(
                    rows.single['updated_at']?.toString() ?? '',
                  );
                  return 0;
                }
              }
              return transaction.update(
                model,
                jsonObj,
                where: 'id = ?',
                whereArgs: [id],
              );
            },
            trackSync: trackSync,
            action: SyncAction.upload,
          );
          _storedAttachments =
              (written > 0 ? jsonObj : existingRows.single)['attachments']
                  as String?;
          if (written > 0) {
            _notifyPersistedChange('updated', trackSync, origin);
          }
          return id!;
        } on NoteEditorBaseChanged {
          updatedAt = previousUpdatedAt;
          rethrow;
        } on _NoteSourceChanged {
          updatedAt = previousUpdatedAt;
          AppLogger.log(
            'Note $id kept unsaved: its lock or identity changed elsewhere',
          );
          snackbar(currentAppLocalizations().failedSaveNote, Colors.red);
          return -1;
        } catch (e) {
          if (!cloudOperationIsCurrent()) rethrow;
          updatedAt = previousUpdatedAt;
          StorageHealthService.instance.reportError(e);
          AppLogger.log("Error updating note: $e");
          snackbar(currentAppLocalizations().failedSaveNote, Colors.red);
          return -1;
        }
      }
      // If not exists, fall through to insert with the existing ID
    }

    jsonObj['sync_id'] = syncId;
    if (jsonObj['created_at'] == null) {
      jsonObj['created_at'] = DateTime.now().toIso8601String();
    }

    try {
      await _persistLocalChange(
        (transaction) async {
          id ??= await allocateLocalId(transaction);
          jsonObj['id'] = id;
          return transaction.insert(model, jsonObj);
        },
        trackSync: trackSync,
        action: SyncAction.upload,
      );
      _storedAttachments = jsonObj['attachments'] as String?;
      createdAt ??= DateTime.parse(jsonObj['created_at'] as String);
      _notifyPersistedChange('created', trackSync, origin);
      return id!;
    } catch (e) {
      if (!cloudOperationIsCurrent()) rethrow;
      updatedAt = previousUpdatedAt;
      snackbar(currentAppLocalizations().failedSaveNote, Colors.red);
      StorageHealthService.instance.reportError(e);
      AppLogger.log("Error saving note: $e");
      id = null;
      return -1;
    }
  }

  // Compare the persisted snapshot, not an earlier in-memory baseline: reverting
  // a real edit must still create a revision. Random encryption nonces are not
  // edits. The caller rechecks the source row in its write transaction.
  Future<bool> _sameStoredNote(
    Map<String, Object?> stored,
    Map<String, dynamic> proposed,
  ) async {
    Future<String> localPlaintext(String value) async {
      final plain = await LocalDataEncryption.instance.decryptString(value);
      if (LocalDataEncryption.isEncrypted(value) &&
          (plain.isEmpty || plain == value)) {
        throw const FormatException('Cannot compare encrypted note content');
      }
      return plain;
    }

    Future<Object?> comparable(String field, Object? value) async {
      if (field == 'content') {
        final plain = await localPlaintext(value as String? ?? '');
        return _locked && _unlocked && _password != null
            ? await _decryptPinContent(plain, _password!)
            : plain;
      }
      if (field == 'attachments') {
        final attachments =
            jsonDecode(await localPlaintext(value as String? ?? '[]')) as List;
        for (final attachment in attachments) {
          final data = attachment['data'];
          if (data is Map && data['encrypted_metadata'] is String) {
            data['encrypted_metadata'] = await localPlaintext(
              data['encrypted_metadata'] as String,
            );
          }
        }
        return jsonEncode(attachments);
      }
      return value;
    }

    try {
      for (final field in proposed.keys) {
        if (field == 'updated_at' || field == 'plain_text') continue;
        // Enabling local encryption must still replace the unprotected row.
        if (field == 'content' &&
            LocalDataEncryption.isEncrypted(stored[field] as String? ?? '') !=
                LocalDataEncryption.isEncrypted(
                  proposed[field] as String? ?? '',
                )) {
          return false;
        }
        if (await comparable(field, stored[field]) !=
            await comparable(field, proposed[field])) {
          return false;
        }
      }
      return true;
    } catch (_) {
      // If comparison is unavailable, retain the normal save path. Never drop
      // a potential edit merely because a fingerprint cannot be established.
      return false;
    }
  }

  Future<void> moveToTrash() async {
    final previousTrashed = trashed;
    final previousArchived = archived;
    final previousPinned = pinned;
    final previousReadOnly = readOnly;
    final rowId = await updateMetadata((note) {
      note.trashed = true;
      note.archived = false;
      note.pinned = false;
      note.readOnly = true;
    });
    if (rowId < 0) {
      trashed = previousTrashed;
      archived = previousArchived;
      pinned = previousPinned;
      readOnly = previousReadOnly;
      return;
    }
    if (id != null) await ReminderCoordinator.instance.cancel(id!);

    // Revoke all share links for this note
    final noteId = id?.toString();
    if (noteId != null && noteId.isNotEmpty) {
      await NoteShareService().revokeAllSharesForNote(noteId);
    }
  }

  Future<void> restoreFromTrash() async {
    final previousTrashed = trashed;
    final previousReadOnly = readOnly;
    final rowId = await updateMetadata((note) {
      note.trashed = false;
      note.readOnly = false;
    });
    if (rowId < 0) {
      trashed = previousTrashed;
      readOnly = previousReadOnly;
      return;
    }

    if (reminder != null && !completed) {
      await ReminderCoordinator.instance.schedule(this);
    }
  }

  Future<void> _deleteLocalFiles() async {
    try {
      final fs = await fileSystem();
      for (final attachment in attachments) {
        final List<String> files = [];

        switch (attachment.type) {
          case AttachmentType.image:
            files.add(attachment.image!.src);
            break;
          case AttachmentType.sketch:
            if (attachment.sketch!.backgroundImage != null) {
              files.add(attachment.sketch!.backgroundImage!);
            }
            if (attachment.sketch!.previewImage != null) {
              files.add(attachment.sketch!.previewImage!);
            }
            if (attachment.sketch!.strokesFilePath != null) {
              files.add(attachment.sketch!.strokesFilePath!);
            }
            break;
          case AttachmentType.audio:
            files.add(attachment.recording!.src);
            break;
        }

        for (final file in files) {
          if (await fs.exists(file)) {
            await fs.delete(file);
          }
        }
      }
    } catch (e) {
      AppLogger.log("Error deleting local files: $e");
    }
  }

  Future<int> delete({
    String? expectedDraftContent,
    bool trackSync = true,
    ModelChangeOrigin origin = ModelChangeOrigin.local,
  }) async {
    _requireCompleteNote();
    // If id is null, the note was never saved - nothing to delete
    if (id == null) {
      return 0;
    }

    // Capture the note id before deletion for sync tracking
    final noteId = id!;

    Map<String, Object?>? draft;
    if (expectedDraftContent != null) {
      final rows = await AppState.db.query(
        model,
        where: 'id = ?',
        whereArgs: [noteId],
        limit: 1,
      );
      if (rows.isEmpty ||
          _differentIdentity(rows.single) ||
          _isStoredLocked(rows.single)) {
        return 0;
      }
      draft = rows.single;
      final stored = await Note.fromJsonAsync(
        Map<String, dynamic>.from(draft),
        strict: true,
      );
      if (stored.content != expectedDraftContent ||
          stored.title != (title ?? '') ||
          stored.attachments.isNotEmpty ||
          stored.reminder != null ||
          stored.pinned ||
          stored.archived ||
          stored.trashed ||
          stored.readOnly ||
          (stored.labels?.isNotEmpty ?? false)) {
        return 0;
      }
    }
    final result = await _persistLocalChange(
      (transaction) async {
        if (draft != null) {
          final rows = await transaction.query(
            model,
            where: 'id = ?',
            whereArgs: [noteId],
          );
          if (rows.isEmpty || !mapEquals(rows.single, draft)) return 0;
        }
        return transaction.delete(model, where: 'id = ?', whereArgs: [noteId]);
      },
      trackSync: trackSync,
      action: SyncAction.delete,
    );
    if (result == 0 && expectedDraftContent != null) return 0;
    if (trackSync) {
      final trigger = syncTriggerOverride;
      if (trigger != null) {
        trigger();
      } else {
        unawaited(NoteSyncService().sync());
      }
    }
    try {
      await ReminderCoordinator.instance.forget(noteId);
    } catch (error, stackTrace) {
      AppLogger.error(
        'Note deleted but reminder cleanup failed',
        error,
        stackTrace,
      );
    }
    requireCloudOperation();
    await _deleteLocalFiles();
    requireCloudOperation();
    super.notifyWithOrigin("deleted", origin);
    return result;
  }

  Future<Map<String, dynamic>> toJsonAsync() async {
    String? contentToSave = content;
    String? plainTextToSave = plainText;

    if (_locked && _unlocked) {
      if (_password == null || _password!.isEmpty) {
        throw const NoteRelockException(
          'Cannot serialize an unlocked locked note without its PIN',
        );
      }
      try {
        contentToSave = await _encryptPinContent(content ?? '', _password!);
      } catch (error) {
        throw NoteRelockException(
          'Failed to protect locked note content for storage',
          error,
        );
      }
    }

    if (!_locked) {
      try {
        plainTextToSave = noteDeltaPlainText(
          document?.toDelta().toJson() ?? const [],
        );
        plainText = plainTextToSave;
      } catch (e) {
        plainTextToSave = '';
      }
    } else {
      plainTextToSave = '';
    }

    // Apply local data encryption to content only
    // Title and plainText are kept unencrypted for search functionality
    final localEncryption = LocalDataEncryption.instance;
    final contentEncrypted = await localEncryption.encryptString(
      contentToSave ?? '',
    );

    final attachmentsJson = await serializeAttachmentsForLocalStorage();

    return {
      'id': id,
      'sync_id': syncId,
      'title': title,
      'labels': labels,
      'content': contentEncrypted,
      'plain_text': plainTextToSave,
      'locked': _locked ? 1 : 0,
      'pinned': pinned ? 1 : 0,
      'trashed': trashed ? 1 : 0,
      'archived': archived ? 1 : 0,
      'read_only': readOnly ? 1 : 0,
      'completed': completed ? 1 : 0,
      'color': color.toARGB32().toString(),
      'updated_at': updatedAt?.toIso8601String(),
      'created_at': createdAt?.toIso8601String(),
      'attachments': attachmentsJson,
      'reminder': reminder != null ? json.encode(reminder!.toJson()) : null,
    };
  }

  /// Serializes attachments exactly as they are stored in the local database.
  /// This is intentionally separate from [toJsonAsync] so local maintenance
  /// tasks can update attachment metadata without writing a stale whole note.
  Future<String> serializeAttachmentsForLocalStorage() async {
    final localEncryption = LocalDataEncryption.instance;
    final policy = _locked
        ? _AttachmentSerializationPolicy.lockedPinBoundary
        : _AttachmentSerializationPolicy.standard;

    // Encrypt sketch data within attachments if files encryption is enabled.
    final encryptedAttachments = <Map<String, dynamic>>[];
    for (final attachment in attachments) {
      final attachmentJson = attachment.toJson();

      // Encrypt sketch metadata (strokes, bgColor, pagePattern) if files encryption is enabled
      if (attachment.type == AttachmentType.sketch &&
          attachment.sketch != null) {
        final sketch = attachment.sketch!;
        if (policy == _AttachmentSerializationPolicy.lockedPinBoundary) {
          // Never duplicate hydrated locked strokes under the app-wide local
          // key. Preserve only a value that already existed so authenticated
          // recovery can migrate the last surviving source without data loss.
          if (sketch.hasEncryptedMetadata) {
            attachmentJson['data'] = {
              ...Map<String, dynamic>.from(
                attachmentJson['data'] as Map<String, dynamic>,
              ),
              'encrypted_metadata': sketch.encryptedMetadata,
            };
          }
          encryptedAttachments.add(attachmentJson);
          continue;
        }
        final sketchMetadata = json.encode({
          'strokes': sketch.strokes.map((s) => s.toString()).toList(),
          'bgColor': sketch.backgroundColor.toARGB32(),
          'pagePattern': sketch.pagePattern.name,
        });
        final metadataEncryptor = localSketchMetadataEncryptOverride;
        final encryptedMetadata = metadataEncryptor != null
            ? await metadataEncryptor(sketchMetadata)
            : await localEncryption.encryptAttachmentMetadata(sketchMetadata);

        // If encrypted (different from original), store as encrypted field
        if (encryptedMetadata != sketchMetadata) {
          attachmentJson['data'] = {
            'encrypted_metadata': encryptedMetadata,
            'previewImage': sketch.previewImage,
            'backgroundImage': sketch.backgroundImage,
            'aspectRatio': sketch.aspectRatio,
            if (sketch.strokesFilePath != null)
              'strokesFilePath': sketch.strokesFilePath,
            if (sketch.strokesContentHash != null)
              'strokesContentHash': sketch.strokesContentHash,
            if (sketch.blurredThumbnail != null)
              'blurredThumbnail': sketch.blurredThumbnail,
            if (sketch.hasEncryptedStrokes)
              'encryptedStrokes': sketch.encryptedStrokes,
          };
        }
      }

      encryptedAttachments.add(attachmentJson);
    }

    return json.encode(encryptedAttachments);
  }

  /// Updates only local attachment metadata when the database row still
  /// matches the snapshot used to produce it.
  ///
  /// Guarding both values catches ordinary edits as well as sync writes that
  /// preserve or reuse an `updated_at` timestamp.
  static Future<bool> updateAttachmentsIfUnchanged({
    required int id,
    required Object? expectedUpdatedAt,
    required Object? expectedAttachments,
    required String attachments,
    DatabaseExecutor? database,
  }) async {
    final updatedRows = await (database ?? AppState.db).rawUpdate(
      '''
      UPDATE note
      SET attachments = ?
      WHERE id = ?
        AND updated_at IS ?
        AND attachments IS ?
      ''',
      [attachments, id, expectedUpdatedAt, expectedAttachments],
    );
    return updatedRows == 1;
  }

  Map<String, dynamic> toJson() {
    final plainTextValue = _locked
        ? ''
        : (noteDeltaPlainText(document?.toDelta().toJson() ?? const []));

    return {
      'id': id,
      'sync_id': syncId,
      'title': title,
      'labels': labels,
      'content': content,
      'plain_text': plainTextValue,
      'locked': _locked ? 1 : 0,
      'pinned': pinned ? 1 : 0,
      'trashed': trashed ? 1 : 0,
      'archived': archived ? 1 : 0,
      'read_only': readOnly ? 1 : 0,
      'completed': completed ? 1 : 0,
      'color': color.toARGB32().toString(),
      'updated_at': updatedAt?.toIso8601String(),
      'created_at': createdAt?.toIso8601String(),
      'attachments': json.encode(attachments.map((a) => a.toJson()).toList()),
      'reminder': reminder != null ? json.encode(reminder!.toJson()) : null,
    };
  }

  static void on(String event, NoteListener callback) {
    BaseModel.on<Note>(event, callback);
  }

  static void off(String event, NoteListener callback) {
    BaseModel.off<Note>(event, callback);
  }

  static void once(String event, NoteListener callback) {
    BaseModel.once<Note>(event, callback);
  }

  static Future<Note?> findById(int noteId) async {
    final rows = await AppState.db.query(
      model,
      where: "id = ?",
      whereArgs: [noteId],
      limit: 1,
    );

    if (rows.isEmpty) {
      return null;
    }

    return Note.fromJsonAsync(rows.first);
  }

  static Future<Note?> findBySyncId(String syncId) async {
    final rows = await AppState.db.query(
      model,
      where: "sync_id = ?",
      whereArgs: [syncId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return Note.fromJsonAsync(rows.first);
  }
}

class _NoteLockStateFingerprint {
  final String value;
  final String? password;

  const _NoteLockStateFingerprint(this.value, this.password);

  factory _NoteLockStateFingerprint.capture(Note note) =>
      _NoteLockStateFingerprint(
        jsonEncode({
          'id': note.id,
          'title': note.title,
          'labels': note.labels,
          'content': note.content,
          'plainText': note.plainText,
          'locked': note._locked,
          'unlocked': note._unlocked,
          'pinned': note.pinned,
          'trashed': note.trashed,
          'archived': note.archived,
          'readOnly': note.readOnly,
          'completed': note.completed,
          'color': note.color.toARGB32(),
          'reminder': note.reminder?.toJson(),
          'createdAt': note.createdAt?.toIso8601String(),
          'updatedAt': note.updatedAt?.toIso8601String(),
          'attachments': note.attachments
              .map(_attachmentLockFingerprint)
              .toList(growable: false),
        }),
        note._password,
      );

  bool matches(Note note) {
    final current = _NoteLockStateFingerprint.capture(note);
    return value == current.value && password == current.password;
  }
}

/// Serializes mutations for one model instance without letting a failed
/// operation prevent later work from running.
class _AsyncMutationQueue {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() action) {
    final operation = _tail.then((_) => action());
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }
}

Map<String, Object?> _attachmentLockFingerprint(NoteAttachment attachment) {
  switch (attachment.type) {
    case AttachmentType.image:
      return attachment.toJson();
    case AttachmentType.audio:
      return attachment.toJson();
    case AttachmentType.sketch:
      final sketch = attachment.sketch!;
      return {
        'type': 'sketch',
        if (attachment.id != null) 'id': attachment.id,
        'previewImage': sketch.previewImage,
        'backgroundImage': sketch.backgroundImage,
        'aspectRatio': sketch.aspectRatio,
        'backgroundColor': sketch.backgroundColor.toARGB32(),
        'pagePattern': sketch.pagePattern.name,
        'blurredThumbnail': sketch.blurredThumbnail,
        'encryptedStrokes': sketch.encryptedStrokes,
        'encryptedMetadata': sketch.encryptedMetadata,
        'strokesFilePath': sketch.strokesFilePath,
        'strokesContentHash': sketch.strokesContentHash,
        'legacyState': sketch.legacyMigrationState.name,
        'legacyError': sketch.legacyMigrationError,
        'strokesHydrated': sketch.hasHydratedStrokeSource,
        'strokes': sketch.strokes
            .map((stroke) => stroke.toString())
            .toList(growable: false),
      };
  }
}

List<NoteAttachment> _deepCopyAttachments(List<NoteAttachment> attachments) =>
    attachments
        .map((attachment) {
          switch (attachment.type) {
            case AttachmentType.image:
              final image = attachment.image!;
              return NoteAttachment.image(
                NoteImage(
                  src: image.src,
                  size: image.size,
                  index: image.index,
                  aspectRatio: image.aspectRatio,
                  lastModified: image.lastModified,
                  blurredThumbnail: image.blurredThumbnail,
                ),
              )..id = attachment.id;
            case AttachmentType.audio:
              final recording = attachment.recording!;
              return NoteAttachment.audio(
                NoteRecording(
                  src: recording.src,
                  length: recording.length,
                  title: recording.title,
                  transcript: recording.transcript,
                ),
              )..id = attachment.id;
            case AttachmentType.sketch:
              final sketch = attachment.sketch!;
              return NoteAttachment.sketch(
                SketchData(
                  previewImage: sketch.previewImage,
                  backgroundImage: sketch.backgroundImage,
                  aspectRatio: sketch.aspectRatio,
                  strokes: sketch.strokes
                      .map(
                        (stroke) => SketchStroke(
                          points: stroke.points,
                          color: stroke.color,
                          size: stroke.size,
                          tool: stroke.tool,
                        ),
                      )
                      .toList(growable: false),
                  backgroundColor: sketch.backgroundColor,
                  pagePattern: sketch.pagePattern,
                  blurredThumbnail: sketch.blurredThumbnail,
                  encryptedStrokes: sketch.encryptedStrokes,
                  encryptedMetadata: sketch.encryptedMetadata,
                  strokesFilePath: sketch.strokesFilePath,
                  strokesContentHash: sketch.strokesContentHash,
                  legacyMigrationState: sketch.legacyMigrationState,
                  legacyMigrationError: sketch.legacyMigrationError,
                  strokesHydrated: sketch.hasHydratedStrokeSource,
                ),
              )..id = attachment.id;
          }
        })
        .toList(growable: false);

bool _publishAttachments(
  List<NoteAttachment> live,
  List<NoteAttachment> prepared,
) {
  if (live.length != prepared.length) {
    return false;
  }

  for (var index = 0; index < live.length; index++) {
    final target = live[index];
    final source = prepared[index];
    if (target.type != source.type) {
      return false;
    }

    target.id = source.id;
    switch (target.type) {
      case AttachmentType.image:
        final targetImage = target.image!;
        final sourceImage = source.image!;
        targetImage.src = sourceImage.src;
        targetImage.size = sourceImage.size;
        targetImage.index = sourceImage.index;
        targetImage.aspectRatio = sourceImage.aspectRatio;
        targetImage.lastModified = sourceImage.lastModified;
        targetImage.blurredThumbnail = sourceImage.blurredThumbnail;
      case AttachmentType.audio:
        final targetRecording = target.recording!;
        final sourceRecording = source.recording!;
        targetRecording.src = sourceRecording.src;
        targetRecording.length = sourceRecording.length;
        targetRecording.title = sourceRecording.title;
        targetRecording.transcript = sourceRecording.transcript;
      case AttachmentType.sketch:
        final targetSketch = target.sketch!;
        final sourceSketch = source.sketch!;
        targetSketch.previewImage = sourceSketch.previewImage;
        targetSketch.backgroundImage = sourceSketch.backgroundImage;
        targetSketch.aspectRatio = sourceSketch.aspectRatio;
        targetSketch.strokes = sourceSketch.strokes;
        targetSketch.backgroundColor = sourceSketch.backgroundColor;
        targetSketch.pagePattern = sourceSketch.pagePattern;
        targetSketch.blurredThumbnail = sourceSketch.blurredThumbnail;
        targetSketch.encryptedStrokes = sourceSketch.encryptedStrokes;
        targetSketch.encryptedMetadata = sourceSketch.encryptedMetadata;
        targetSketch.strokesFilePath = sourceSketch.strokesFilePath;
        targetSketch.strokesContentHash = sourceSketch.strokesContentHash;
        targetSketch.legacyMigrationState = sourceSketch.legacyMigrationState;
        targetSketch.legacyMigrationError = sourceSketch.legacyMigrationError;
        if (sourceSketch.hasHydratedStrokeSource) {
          targetSketch.markStrokesHydrated();
        } else {
          targetSketch.markStrokesUnhydrated();
        }
    }
  }
  return true;
}

_NoteSchema _createSchema() {
  final schema = _NoteSchema();
  BaseModel.registerSchema<Note>(schema);
  return schema;
}

class _NoteSchema implements ModelSchema<Note> {
  @override
  Future<void> createTable(Database db) async {
    await db.execute("""
      CREATE TABLE IF NOT EXISTS note (
        id INTEGER PRIMARY KEY,
        sync_id TEXT,
        title TEXT,
        color TEXT,
        content TEXT,
        reminder TEXT,
        remote_id TEXT,
        labels TEXT DEFAULT "",
        locked INTEGER DEFAULT 0,
        pinned INTEGER DEFAULT 0,
        trashed INTEGER DEFAULT 0,
        plain_text TEXT DEFAULT "",
        archived INTEGER DEFAULT 0,
        read_only INTEGER DEFAULT 0,
        completed INTEGER DEFAULT 0,
        attachments TEXT DEFAULT '[]',
        created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
        updated_at DATETIME DEFAULT CURRENT_TIMESTAMP
      );
    """);
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_note_sync_id '
      'ON note(sync_id) WHERE sync_id IS NOT NULL',
    );
  }

  @override
  Future<void> upgradeTable(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 8 && newVersion >= 8) {
      final columns = await db.rawQuery('PRAGMA table_info(note)');
      if (!columns.any((column) => column['name'] == 'sync_id')) {
        await db.execute('ALTER TABLE note ADD COLUMN sync_id TEXT');
      }
    }
  }

  @override
  Future<List<Note>> get(List<dynamic> args) async {
    final rows = await getOrCountRows(false, args);
    return await decodeRows(rows);
  }

  Future<List<Note>> decodeRows(List<Map<String, dynamic>> rows) async {
    // Bound in-flight field decryption when reopening a restored library.
    const batchSize = 16;
    final notes = <Note>[];
    for (var start = 0; start < rows.length; start += batchSize) {
      notes.addAll(
        await Future.wait(
          rows.skip(start).take(batchSize).map(Note.fromJsonAsync),
        ),
      );
    }
    return notes;
  }

  @override
  Future<int> count(List<dynamic> args) async {
    final rows = await getOrCountRows(true, args);
    if (rows.isNotEmpty && rows.first.containsKey('count')) {
      return rows.first['count'] as int;
    }
    return 0;
  }

  Future<List<Map<String, dynamic>>> getOrCountRows(
    bool count,
    List<dynamic> args,
  ) async {
    NoteType filter = args.isNotEmpty ? args[0] as NoteType : NoteType.all;
    final filterLabels = Note.normalizeLabelNames(
      args.length > 1 ? (args[1] as List<String>? ?? const []) : const [],
    );
    String? searchQuery = args.length > 2 ? args[2] as String? : null;
    String? color = args.length > 3 ? args[3] as String? : null;
    bool? withoutLabel = args.length > 4 ? args[4] as bool? : null;
    final matchAllLabels = args.length > 5 ? args[5] as bool : true;

    List<String> whereClauses = [
      switch (filter) {
        NoteType.archived => "archived = 1",
        NoteType.locked => "locked = 1",
        NoteType.pinned => "pinned = 1",
        NoteType.trashed => "trashed = 1",
        NoteType.reminder => "reminder IS NOT NULL AND trashed = 0 AND (completed = 0 OR reminder LIKE '%Daily%' OR reminder LIKE '%Weekly%' OR reminder LIKE '%Monthly%' OR reminder LIKE '%Yearly%')",
        _ => "trashed = 0 AND archived = 0",
      },
    ];

    List<String> whereArgs = [];
    if (searchQuery != null && searchQuery.isNotEmpty) {
      // Escape special characters and use parameterized query to prevent SQL injection
      final sanitizedQuery = searchQuery
          .replaceAll('%', '\\%')
          .replaceAll('_', '\\_');
      whereClauses.add(
        "(title LIKE ? ESCAPE '\\' OR plain_text LIKE ? ESCAPE '\\')",
      );
      whereArgs.add('%$sanitizedQuery%');
      whereArgs.add('%$sanitizedQuery%');
    }

    if (color != null && color.isNotEmpty) {
      whereClauses.add("color = ?");
      whereArgs.add(color);
    }

    if (filterLabels.isEmpty) {
      if (withoutLabel == true) {
        whereClauses.add("(labels IS NULL OR labels = '')");
      }
      return await AppState.db.rawQuery('''
          SELECT ${count ? "COUNT(id) as count" : "*"}
          FROM note
          WHERE ${whereClauses.join(" AND ")}
          ORDER BY pinned DESC, updated_at DESC;
        ''', whereArgs);
    }

    final placeholders = List.filled(filterLabels.length, '?').join(', ');
    // Match Dart's trim whitespace when splitting persisted comma-separated labels.
    const whitespace =
        '\u0009\u000a\u000b\u000c\u000d\u0020\u0085\u00a0'
        '\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008'
        '\u2009\u200a\u2028\u2029\u202f\u205f\u3000\ufeff';
    return await AppState.db.rawQuery(
      '''
        WITH RECURSIVE splitter(id, part, rest) AS (
          SELECT id, '', labels || ','
          FROM note
          WHERE labels IS NOT NULL AND labels <> ''
          UNION ALL
          SELECT
            id,
            TRIM(SUBSTR(rest, 1, INSTR(rest, ',') - 1), '$whitespace'),
            SUBSTR(rest, INSTR(rest, ',') + 1)
          FROM splitter
          WHERE rest <> ''
        )
        SELECT ${count ? "COUNT(n.id) as count" : "n.*"}
        FROM note n
        WHERE ${whereClauses.join(" AND ")}
          AND n.id IN (
            SELECT id FROM splitter
            WHERE part IN ($placeholders)
            GROUP BY id
            ${matchAllLabels ? 'HAVING COUNT(DISTINCT part) = ?' : ''}
          )
        ORDER BY n.pinned DESC, n.updated_at DESC;
      ''',
      [...whereArgs, ...filterLabels, if (matchAllLabels) filterLabels.length],
    );
  }
}
