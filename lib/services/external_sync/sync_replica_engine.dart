import 'dart:typed_data';

import 'package:better_keep/services/note_sync_base.dart';
import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../../models/app_progress.dart';
import '../async_keyed_serializer.dart';
import '../bounded_async.dart';
import '../note_sync_batch.dart';
import 'sync_cancellation.dart';
import 'sync_limits.dart';
import 'sync_provider_adapter.dart';
import 'sync_mutation_journal.dart';
import 'sync_replica_store.dart';
import 'sync_revision.dart';

export 'sync_cancellation.dart' show SyncReplicaCancelled;

/// Implemented by the app's encrypted payload/media codec. Object IDs are the
/// SHA-256 of encrypted bytes; identical IDs always represent identical bytes.
abstract interface class SyncReplicaContent {
  Future<bool> contains(String objectId);
  Future<Uint8List?> read(String objectId);
  Future<void> cache(String objectId, Uint8List bytes);

  /// All referenced objects are already cached. Update notes/labels/order in
  /// this transaction, preserving the supplied revision and modification time.
  Future<void> apply(Transaction txn, SyncRevision revision);
}

/// Optional local-cache read that rejects oversized files before buffering.
/// Missing/corrupt or larger-than-uploadBufferBytes objects return null and use
/// the serialized full-object path instead.
abstract interface class SmallSyncReplicaContent {
  Future<Uint8List?> readSmall(String objectId);
}

/// Content implementations may prepare files/decryption outside the SQLite
/// transaction. The returned action must still check the local change journal.
abstract interface class PreparingSyncReplicaContent {
  Future<PreparedSyncApplication> prepare(
    SyncRevision revision, {
    NoteSyncConflict? conflict,
  });
  Future<void> captureLocalChanges();
  Future<SyncVersion?> localVersion(SyncEntityKind kind, String entityId);
}

class PreparedSyncApplication {
  const PreparedSyncApplication({required this.apply, this.didCommit});
  final Future<void> Function(Transaction) apply;
  final Future<void> Function()? didCommit;
}

/// A newer local edit is durable but its encrypted objects are still preparing.
class SyncLocalMutationPending implements Exception {
  const SyncLocalMutationPending();
}

/// Shared two-way replication; adapters contain no conflict or fan-out policy.
class SyncReplicaEngine {
  SyncReplicaEngine({
    required this.store,
    required this.content,
    required this.isCurrent,
    this.availableAdapters,
    this.onPublished,
    this.isEmptyLibrary,
    this.onProgress,
  });

  final Future<bool> Function()? isEmptyLibrary;
  final noteBatch = NoteSyncBatch();
  final void Function(String connectionId)? onPublished;
  final void Function(SyncProviderAdapter adapter, NoteTransfer progress)?
  onProgress;
  final SyncReplicaStore store;
  final SyncReplicaContent content;
  final bool Function() isCurrent;
  final Iterable<SyncProviderAdapter> Function()? availableAdapters;
  final Map<
    String,
    ({SyncProviderAdapter adapter, bool downloadOnly, Future<void> task})
  >
  _running = {};
  final _tasks = <Future<void>, String>{};

  Future<void> sync(SyncProviderAdapter adapter, {bool downloadOnly = false}) {
    final running = _running[adapter.connectionId];
    if (running != null) {
      if (identical(running.adapter, adapter) &&
          running.downloadOnly == downloadOnly) {
        return running.task;
      }
      return _track(
        adapter.connectionId,
        running.task.then(
          (_) => sync(adapter, downloadOnly: downloadOnly),
          onError: (Object _, StackTrace _) =>
              sync(adapter, downloadOnly: downloadOnly),
        ),
      );
    }
    final task = _track(
      adapter.connectionId,
      _sync(adapter, downloadOnly: downloadOnly).whenComplete(() {
        _running.remove(adapter.connectionId);
      }),
    );
    _running[adapter.connectionId] = (
      adapter: adapter,
      downloadOnly: downloadOnly,
      task: task,
    );
    return task;
  }

  Future<void> _track(String connectionId, Future<void> operation) {
    late final Future<void> task;
    task = operation.whenComplete(() => _tasks.remove(task));
    _tasks[task] = connectionId;
    return task;
  }

  Future<void> waitForIdle({String? connectionId}) async {
    while (true) {
      final pending = _tasks.entries
          .where((entry) => connectionId == null || entry.value == connectionId)
          .map((entry) => entry.key)
          .toList();
      if (pending.isEmpty) return;
      await Future.wait(
        pending.map(
          (task) =>
              task.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
        ),
      );
    }
  }

  Future<void> _sync(
    SyncProviderAdapter adapter, {
    required bool downloadOnly,
  }) async {
    _guard();
    final preparing = content is PreparingSyncReplicaContent
        ? content as PreparingSyncReplicaContent
        : null;
    final checkpoint = await store.checkpoint(adapter.connectionId);
    _guard();
    // Resume a completed listing's downloads immediately. A partial listing
    // must finish first so its inbox and download total cover the whole scan.
    if (checkpoint != null && checkpoint.checkedNotes == null) {
      await _applyInbox(adapter, deferIdentityConflicts: true);
    }
    final meter = NoteTransferMeter(
      checkpoint == null
          ? NoteTransferStage.checking
          : NoteTransferStage.checkingUpdates,
      null,
      (progress) {
        if (isCurrent()) onProgress?.call(adapter, progress);
      },
    );
    if (preparing != null && !downloadOnly) {
      await preparing.captureLocalChanges();
      _guard();
    }
    var cursor = checkpoint?.cursor;
    var resetCursor = false;
    var checkedBeforePage = checkpoint?.checkedNotes ?? 0;
    var reported = checkedBeforePage;
    if (reported > 0) meter.advance(reported);
    void reportChecked(int onPage) {
      final checked = checkedBeforePage + onPage;
      if (checked <= reported) return;
      meter.advance(checked - reported);
      reported = checked;
    }

    try {
      while (true) {
        _guard();
        late final SyncChangePage page;
        try {
          page = await adapter.changes(cursor, onCheckedNotes: reportChecked);
        } on SyncProviderFailure catch (error) {
          if (error.kind != SyncProviderFailureKind.invalidCursor ||
              resetCursor) {
            rethrow;
          }
          cursor = null;
          // The full listing replays earlier pages. Resume reporting once it
          // passes the previous count.
          checkedBeforePage = 0;
          resetCursor = true;
          continue;
        }
        _guard();
        if (page.hasMore && page.cursor == cursor) {
          throw const SyncProviderFailure(SyncProviderFailureKind.corruptData);
        }
        // Count the whole incoming phase before applying it. Only the current
        // page is held in memory. Persist the page, cursor and phase together.
        await store.stagePage(
          adapter.connectionId,
          page,
          checkedBeforePage: checkedBeforePage,
          ensureCurrent: _guard,
        );
        final pageNotes = page.revisions
            .where((r) => r.kind == SyncEntityKind.note)
            .length;
        reportChecked(pageNotes);
        checkedBeforePage += pageNotes;
        cursor = page.cursor;
        if (!page.hasMore) break;
      }
    } on SyncReplicaCancelled {
      rethrow;
    } catch (error, stack) {
      // Restore valid staged notes even when discovery fails, then report the
      // original failure. Cancellation must never start this fallback.
      meter.flush();
      _guard();
      try {
        await _applyInbox(adapter, deferIdentityConflicts: true);
      } on SyncReplicaCancelled {
        rethrow;
      } catch (_) {
        // Keep the listing failure and durable inbox for the next attempt.
      }
      _guard();
      Error.throwWithStackTrace(error, stack);
    }
    meter.flush();
    await _applyInbox(adapter, deferIdentityConflicts: true);
    if (preparing != null && !downloadOnly) {
      await preparing.captureLocalChanges();
      _guard();
    }
    // Fetch all pages before rejecting a retained identity conflict: a valid
    // newer revision can supersede it. Unresolved conflicts still fail closed.
    // This also resolves local edits materialized during the download.
    await _applyInbox(adapter);
    if (downloadOnly) return;
    await preparing?.captureLocalChanges();
    _guard();
    final count = await store.pendingNoteCount(adapter.connectionId);
    final change = await store.pendingNoteChange(adapter.connectionId);
    _guard();
    await noteBatch.run(
      count,
      (meter) => _publishPending(adapter, preparing, meter),
      stage: NoteTransferStage.uploading,
      change: change,
      onProgress: (value) => onProgress?.call(adapter, value),
    );
    if (adapter is SyncIndexMaintenance) {
      _guard();
      await (adapter as SyncIndexMaintenance).maintainIndex();
      _guard();
    }
  }

  Future<void> _publishPending(
    SyncProviderAdapter adapter,
    PreparingSyncReplicaContent? preparing,
    NoteTransferMeter upload,
  ) async {
    (String, String)? after;
    while (true) {
      final pending = await store.pending(adapter.connectionId, after: after);
      if (pending.isEmpty) break;
      if (pending.length > 1 &&
          adapter is BatchSyncWriter &&
          await (adapter as BatchSyncWriter).supportsBatchWrites) {
        await _publishBatchPage(adapter, pending, preparing, upload);
        after = (pending.last.kind.name, pending.last.entityId);
        continue;
      }
      // Keep this bounded by the pending page. Immutable objects shared by
      // several notes need only one successful upload to this provider per page.
      // Never retain this across runs: retries must recheck remote durability.
      final uploadedObjects = <String, Future<void>>{};
      final fullObjectTransfers = AsyncKeyedSerializer<bool>();
      Future<void> putObject(String id) =>
          uploadedObjects.putIfAbsent(id, () async {
            if (content case SmallSyncReplicaContent local) {
              _guard();
              final cached = await local.readSmall(id);
              _guard();
              if (cached != null) {
                if (cached.length > SyncLimits.uploadBufferBytes) {
                  throw const SyncProviderFailure(
                    SyncProviderFailureKind.corruptData,
                  );
                }
                _verify(id, cached);
                await adapter.putObject(id, cached);
                _guard();
                return;
              }
            }
            // Unknown/large objects stay serial through their upload. Verified small
            // cached objects above can progress without waiting on this lane.
            final small = await fullObjectTransfers.run<Uint8List?>(
              true,
              () async {
                _guard();
                final bytes = await _object(id, adapter);
                if (bytes.length <= SyncLimits.uploadBufferBytes) return bytes;
                await adapter.putObject(id, bytes);
                _guard();
                return null;
              },
            );
            if (small != null) {
              _guard();
              await adapter.putObject(id, small);
              _guard();
            }
          });
      await forEachBounded(pending, (revision) async {
        _guard();
        if (!await _isOutgoingCurrent(revision, preparing)) {
          if (revision.kind == SyncEntityKind.note) upload.exclude();
          return;
        }
        for (final id in [...revision.blobIds, ?revision.payloadObjectId]) {
          await putObject(id);
        }
        if (!await _isOutgoingCurrent(revision, preparing)) {
          if (revision.kind == SyncEntityKind.note) upload.exclude();
          return;
        }
        await adapter.publish(revision);
        _guard();
        await store.database.transaction((txn) async {
          _guard();
          await store.acknowledge(txn, adapter.connectionId, revision);
          await NoteSyncBase.published(
            txn,
            revision,
            parentRevisionId: revision.parentRevisionId,
          );
          await store.queueSignal(
            txn,
            adapter.connectionId,
            revision.revisionId,
          );
          _guard();
        });
        if (revision.kind == SyncEntityKind.note) upload.advance();
        onPublished?.call(adapter.connectionId);
      });
      after = (pending.last.kind.name, pending.last.entityId);
    }
  }

  Future<void> _publishBatchPage(
    SyncProviderAdapter adapter,
    List<SyncRevision> pending,
    PreparingSyncReplicaContent? preparing,
    NoteTransferMeter upload,
  ) async {
    final writer = adapter as BatchSyncWriter;
    final objects = <String, Uint8List>{};
    final uploaded = <String>{};
    final ready = <SyncRevision>[];
    var size = 0;
    Future<void> flush() async {
      if (objects.isEmpty) return;
      _guard();
      await writer.putObjects(Map.unmodifiable(objects));
      _guard();
      uploaded.addAll(objects.keys);
      objects.clear();
      size = 0;
    }

    for (final revision in pending) {
      if (!await _isOutgoingCurrent(revision, preparing)) continue;
      for (final id in [...revision.blobIds, ?revision.payloadObjectId]) {
        if (uploaded.contains(id) || objects.containsKey(id)) continue;
        final bytes = await _object(id, adapter);
        if (size + bytes.length > SyncLimits.batchBytes ||
            objects.length >= SyncLimits.batchFiles) {
          await flush();
        }
        if (bytes.length > SyncLimits.batchBytes) {
          // Preserve the existing serial/chunked path for large attachments.
          await adapter.putObject(id, bytes);
          _guard();
          uploaded.add(id);
        } else {
          objects[id] = bytes;
          size += bytes.length;
        }
      }
      ready.add(revision);
    }
    await flush();
    final current = <SyncRevision>[];
    for (final revision in ready) {
      if (await _isOutgoingCurrent(revision, preparing)) current.add(revision);
    }
    final skipped =
        pending.where((r) => r.kind == SyncEntityKind.note).length -
        current.where((r) => r.kind == SyncEntityKind.note).length;
    if (skipped > 0) upload.exclude(skipped);
    if (current.isEmpty) return;
    _guard();
    await writer.publishBatch(current);
    _guard();
    // A partial/lost batch response leaves every revision pending for verified
    // immutable retry. Never infer remote durability from upload-session start.
    await store.database.transaction((txn) async {
      for (final revision in current) {
        _guard();
        await store.acknowledge(txn, adapter.connectionId, revision);
        await NoteSyncBase.published(
          txn,
          revision,
          parentRevisionId: revision.parentRevisionId,
        );
      }
      await store.queueSignal(
        txn,
        adapter.connectionId,
        current.last.revisionId,
      );
      _guard();
    });
    for (final revision in current) {
      if (revision.kind == SyncEntityKind.note) upload.advance();
    }
    onPublished?.call(adapter.connectionId);
  }

  Future<bool> _isOutgoingCurrent(
    SyncRevision revision,
    PreparingSyncReplicaContent? preparing,
  ) async {
    final current = await store.current(
      store.database,
      revision.kind,
      revision.entityId,
    );
    final local = await preparing?.localVersion(
      revision.kind,
      revision.entityId,
    );
    _guard();
    return current?.revisionId == revision.revisionId &&
        (local == null || local.compareTo(revision) <= 0);
  }

  Future<void> _applyInbox(
    SyncProviderAdapter adapter, {
    bool deferIdentityConflicts = false,
  }) async {
    final count = await store.incomingNoteCount(adapter.connectionId);
    _guard();
    await noteBatch.run(
      count,
      (meter) => _applyIncoming(adapter, deferIdentityConflicts, meter),
      isEmptyLibrary: isEmptyLibrary,
      onProgress: (value) => onProgress?.call(adapter, value),
    );
  }

  Future<void> _applyIncoming(
    SyncProviderAdapter adapter,
    bool deferIdentityConflicts,
    NoteTransferMeter meter,
  ) async {
    (String, String, String)? after;
    // Progress counts notes: several staged revisions of one note settle once,
    // as counted by incomingNoteCount.
    String? entity;
    SyncRevision? newest;
    var downloaded = false;
    void settle() {
      if (newest case final last? when !last.deleted) {
        downloaded ? meter.advance() : meter.exclude();
      }
    }

    while (true) {
      // Commit the first network batch promptly, including after a restart.
      // Later pages retain the normal bulk prefetch throughput.
      final incoming = await store.inbox(
        adapter.connectionId,
        after: after,
        limit: after == null ? 16 : 100,
      );
      if (incoming.isEmpty) break;
      await _prefetchSmallObjects(adapter, incoming);
      for (final revision in incoming) {
        _guard();
        final countsAsDownload =
            revision.kind == SyncEntityKind.note && !revision.deleted;
        if (revision.kind == SyncEntityKind.note) {
          if (revision.entityId != entity) {
            settle();
            entity = revision.entityId;
            newest = null;
            downloaded = false;
          }
          final last = newest;
          if (last == null || revision.compareTo(last) > 0) newest = revision;
        }
        var before = await store.current(
          store.database,
          revision.kind,
          revision.entityId,
        );
        final preparing = content is PreparingSyncReplicaContent
            ? content as PreparingSyncReplicaContent
            : null;
        var local = await preparing?.localVersion(
          revision.kind,
          revision.entityId,
        );
        _guard();
        if (await _adoptEquivalent(revision, before)) {
          before = revision;
          local = revision;
        }
        final conflict = preparing == null
            ? null
            : await NoteSyncBase.detect(
                store.database,
                revision,
                incomingParent: revision.parentRevisionId,
                descendsFrom: (id, ancestor) =>
                    _descendsFrom(adapter, revision, id, ancestor),
              );
        _guard();
        if (conflict == null &&
            local != null &&
            local.compareTo(revision) > 0 &&
            (before == null || local.compareTo(before) > 0)) {
          // The newer edit is not encrypted yet. Do not download obsolete media
          // (which may no longer exist) or allow it to block the winning upload.
          continue;
        }
        final newer =
            conflict != null ||
            before == null ||
            revision.compareTo(before) > 0;
        if (newer) {
          for (final id in [...revision.blobIds, ?revision.payloadObjectId]) {
            await _object(id, adapter);
          }
        }
        final application = newer && preparing != null
            ? await preparing.prepare(revision, conflict: conflict)
            : null;
        var applied = false;
        try {
          await store.database.transaction((txn) async {
            _guard();
            if (conflict != null
                ? await store.acceptConflicting(txn, revision)
                : await store.accept(txn, revision)) {
              if (application != null) {
                await application.apply(txn);
              } else {
                await content.apply(txn, revision);
              }
              applied = true;
            } else if ((await store.current(
                  txn,
                  revision.kind,
                  revision.entityId,
                ))?.revisionId ==
                revision.revisionId) {
              await NoteSyncBase.published(
                txn,
                revision,
                parentRevisionId: revision.parentRevisionId,
              );
            }
            await store.acknowledge(txn, adapter.connectionId, revision);
            await store.removeIncoming(txn, adapter.connectionId, revision);
            _guard();
          });
        } on SyncRevisionIdentityConflict {
          if (!deferIdentityConflicts) rethrow;
          // The transaction rolled back. Keep this entry for the strict final
          // pass; never apply or acknowledge its conflicting content.
          continue;
        } on SyncLocalMutationPending {
          // Keep the inbox record: a later pass can compare it to the prepared
          // local winner. Other notes and destinations can continue meanwhile.
          continue;
        }
        if (applied && application?.didCommit != null) {
          await application!.didCommit!();
        }
        if (countsAsDownload && applied) downloaded = true;
      }
      after = (
        incoming.last.kind.name,
        incoming.last.entityId,
        incoming.last.revisionId,
      );
    }
    settle();
  }

  Future<bool> _descendsFrom(
    SyncProviderAdapter adapter,
    SyncRevision incoming,
    String revisionId,
    String ancestorId,
  ) async {
    String? next = revisionId;
    for (var steps = 0; next != null && steps < 64; steps++) {
      if (next == ancestorId) return true;
      final staged = await store.incomingRevision(
        adapter.connectionId,
        incoming.kind,
        incoming.entityId,
        next,
      );
      next = staged?.parentRevisionId;
    }
    return false;
  }

  /// Devices can hold the same edit under different revision IDs, such as notes
  /// each device bootstrapped before the mutation journal existed. A local
  /// revision that no provider has acknowledged, with the same timestamp and
  /// content as the incoming one, takes the incoming identity instead of
  /// uploading a duplicate. Published revisions keep the normal ordering.
  Future<bool> _adoptEquivalent(
    SyncRevision incoming,
    SyncRevision? before,
  ) async {
    if (before == null ||
        before.revisionId == incoming.revisionId ||
        before.modifiedAtMicros != incoming.modifiedAtMicros ||
        before.deleted != incoming.deleted ||
        !before.sameFingerprint(incoming)) {
      return false;
    }
    final adopted = await store.database.transaction((txn) async {
      _guard();
      final local = await SyncMutationJournal.current(
        txn,
        incoming.kind,
        incoming.entityId,
      );
      final current = await store.current(
        txn,
        incoming.kind,
        incoming.entityId,
      );
      if (local == null ||
          local.revisionId != before.revisionId ||
          current?.revisionId != before.revisionId ||
          await store.isPublished(txn, before)) {
        return false;
      }
      await store.adoptEquivalent(txn, incoming);
      await SyncMutationJournal.withoutCapture(
        txn,
        () => SyncMutationJournal.received(txn, incoming, local.localId),
      );
      _guard();
      return true;
    });
    _guard();
    return adopted;
  }

  Future<void> _prefetchSmallObjects(
    SyncProviderAdapter adapter,
    List<SyncRevision> incoming,
  ) async {
    if (adapter is! SmallSyncObjectReader) return;
    final reader = adapter as SmallSyncObjectReader;
    if (!await reader.supportsSmallReads) return;
    _guard();
    final preparing = content is PreparingSyncReplicaContent
        ? content as PreparingSyncReplicaContent
        : null;
    final candidates = <String>{};
    for (final revision in incoming) {
      final current = await store.current(
        store.database,
        revision.kind,
        revision.entityId,
      );
      final local = await preparing?.localVersion(
        revision.kind,
        revision.entityId,
      );
      _guard();
      if ((current != null && revision.compareTo(current) <= 0) ||
          (local != null && local.compareTo(revision) > 0)) {
        continue;
      }
      candidates.addAll([...revision.blobIds, ?revision.payloadObjectId]);
    }
    final missing = <String>[];
    // Existence is only a prefetch hint; _object still verifies cached bytes.
    for (final id in candidates) {
      if (!await content.contains(id)) missing.add(id);
      _guard();
    }
    ({Object error, StackTrace stack})? cacheFailure;
    try {
      await forEachBounded(missing, (id) async {
        _guard();
        final bytes = await reader.readSmallObject(id);
        _guard();
        if (bytes == null) return;
        if (bytes.length > SyncLimits.prefetchBytes) {
          throw const SyncProviderFailure(SyncProviderFailureKind.corruptData);
        }
        _verify(id, bytes);
        try {
          await content.cache(id, bytes);
        } catch (error, stack) {
          cacheFailure ??= (error: error, stack: stack);
          rethrow;
        }
        _guard();
      }, concurrency: 8);
    } catch (_) {
      _guard();
      final failure = cacheFailure;
      if (failure != null) {
        Error.throwWithStackTrace(failure.error, failure.stack);
      }
      // Network prefetch failures fall back to verified serial reads.
    }
  }

  void _guard() {
    if (!isCurrent()) throw const SyncReplicaCancelled();
  }

  Future<Uint8List> _object(String id, SyncProviderAdapter preferred) async {
    _guard();
    final cached = await content.read(id);
    _guard();
    if (cached != null) {
      _verify(id, cached);
      return cached;
    }
    // Provider storage is immutable and IDs authenticate ciphertext. A cache
    // eviction must not strand a revision already retained on another provider.
    final tried = <String>{};
    SyncProviderFailure? failure;
    for (final adapter in [preferred, ...?availableAdapters?.call()]) {
      if (!tried.add(adapter.connectionId)) continue;
      _guard();
      late Uint8List bytes;
      try {
        bytes = await adapter.readObject(id);
        _guard();
        _verify(id, bytes);
      } on SyncReplicaCancelled {
        rethrow;
      } catch (error) {
        _guard();
        failure ??= error is SyncProviderFailure
            ? error
            : const SyncProviderFailure(SyncProviderFailureKind.unavailable);
        continue;
      }
      await content.cache(id, bytes);
      _guard();
      return bytes;
    }
    throw failure ??
        const SyncProviderFailure(SyncProviderFailureKind.unavailable);
  }

  static void _verify(String id, Uint8List bytes) {
    if (sha256.convert(bytes).toString() != id) {
      throw const SyncProviderFailure(SyncProviderFailureKind.corruptData);
    }
  }
}
