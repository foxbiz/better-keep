import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:better_keep/models/label.dart';
import 'package:better_keep/models/note.dart';
import 'package:better_keep/pages/content_preview_page.dart';
import 'package:better_keep/pages/note_editor/note_editor.dart';
import 'package:better_keep/services/auth_service.dart';
import 'package:better_keep/services/file_system.dart'
    show currentAccountFileGeneration;
import 'package:better_keep/services/firebase_scoped_preferences.dart';
import 'package:better_keep/services/shared_image_note_service.dart';
import 'package:better_keep/services/ios_image_share_inbox.dart';
import 'package:better_keep/services/post_sign_in_coordinator.dart';
import 'package:better_keep/state.dart';
import 'package:better_keep/utils/l10n_helper.dart';
import 'package:better_keep/utils/logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';

/// Called only after startup services settle. Backgrounded engines may not
/// produce a frame, so rendering must not leave imports waiting forever.
void completeImageIntentStartup(Completer<void> ready) {
  final watchdog = Timer(const Duration(seconds: 5), () {
    if (!ready.isCompleted) ready.complete();
  });
  WidgetsBinding.instance.addPostFrameCallback((_) {
    watchdog.cancel();
    if (!ready.isCompleted) ready.complete();
  });
  WidgetsBinding.instance.ensureVisualUpdate();
}

/// Service to handle intents for opening/sharing files
class IntentHandlerService {
  static IntentHandlerService? _instance;
  static IntentHandlerService get instance {
    _instance ??= IntentHandlerService();
    return _instance!;
  }

  IntentHandlerService({
    SharedImageNoteService? imageNotes,
    ReceiveSharingIntent? sharingIntent,
    this.importIosImages,
    void Function(Note)? openImageNote,
    this.signedInUid = _currentUid,
  }) : _imageNotes = imageNotes ?? SharedImageNoteService(),
       _openImageNote = openImageNote ?? _openImageEditor,
       _sharingIntent = sharingIntent ?? ReceiveSharingIntent.instance;

  final ReceiveSharingIntent _sharingIntent;
  final Future<int> Function()? importIosImages;
  final String? Function() signedInUid;
  static String? _currentUid() => AuthService.currentUser?.uid;
  final void Function(Note) _openImageNote;
  late final _iosInbox = IosImageShareInbox(
    _imageNotes,
    onImportFailed: _showImageError,
    onImported: _openImageNote,
    onBusy: _setImageImportBusy,
    isStopped: () => _signOut != null,
  );
  final ValueNotifier<bool> importingImages = ValueNotifier(false);
  int _imageImports = 0;

  void _setImageImportBusy(bool busy) {
    _imageImports += busy ? 1 : -1;
    importingImages.value = _imageImports > 0;
  }

  bool _checkAgain = false;
  bool _inboxUnavailable = false;
  bool get _supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  final SharedImageNoteService _imageNotes;
  Future<void>? _initialIntentCheck;
  Future<void> _ready = Future.value();
  Completer<void> _readyGate = Completer<void>()..complete();
  Future<void> _sharedFilesTail = Future.value();
  // Bounds platforms whose shares exist only in memory.
  // Android shares stay in its store until completed, which limits them itself.
  static const _maxQueuedShares = 16;
  static const _maxImportAttempts = 3;
  static const _androidShares = MethodChannel(
    'receive_sharing_intent/messages',
  );
  int _queuedShares = 0;
  bool _queueFullReported = false;

  StreamSubscription? _intentDataStreamSubscription;
  bool _initialized = false;

  // While set, the open library is being replaced and nothing may be imported.
  Completer<void>? _signOut;
  final _imports = <Future<void>>{};
  final _offered = <String>{};

  /// Holds new imports and waits for the current one, so that none can end in
  /// the next account's library. Held shares stay on disk.
  Future<void> pauseForSignOut() async {
    _signOut ??= Completer<void>();
    if (_supported) {
      try {
        // The stores must not deliver the old library's shares to the next one.
        // Those that still arrive stay with its account on Android and have no
        // owner on iOS.
        await _shares.invokeMethod<void>('seal');
      } on MissingPluginException catch (_) {
      } on PlatformException catch (error) {
        // Without its container iOS has no inbox to protect.
        if (error.code != 'image_share_unavailable') rethrow;
      }
    }
    await Future.wait(_imports.toList());
  }

  void resumeAfterSignOut() {
    _signOut?.complete();
    _signOut = null;
    unawaited(checkPendingIntents().catchError(_reportUnhandledShare));
  }

  Future<T> _importing<T>(Future<T> Function() action) async {
    await _waitUntilReady();
    while (_signOut != null) {
      await _signOut!.future;
      await _waitUntilReady();
    }
    final settled = Completer<void>();
    _imports.add(settled.future);
    try {
      return await action();
    } finally {
      _imports.remove(settled.future);
      settled.complete();
    }
  }

  static bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static MethodChannel get _shares =>
      _isAndroid ? _androidShares : IosImageShareInbox.channel;

  /// Names the open library, so the native store delivers only its shares.
  /// Null means that it cannot be identified or is being replaced.
  Future<({String? uid})?> _nameLibrary() async {
    if (!_supported) return null;
    final prefs = await AppState.prefs;
    final library = currentAccountFileGeneration(prefs);
    if (_signOut != null || library == null) return null;
    final scope = FirebaseScopedPreferences.scopeForPreferences(prefs);
    final uid = prefs.getString(scope.preferenceKey('user_uid'));
    try {
      await _shares.invokeMethod<void>('owner', {
        'library': '${scope.name}/$library',
        'account': uid == null ? null : '${scope.name}/$uid',
      });
    } on MissingPluginException catch (_) {}
    return (uid: uid);
  }

  // False when no library can be identified, or when another account is signed
  // in over the open one, which then stays hidden.
  Future<bool> _libraryIsUsable() async {
    final library = await _nameLibrary();
    if (library == null) return false;
    if (library.uid == null) return true;
    final uid = signedInUid();
    return uid == null || library.uid == uid;
  }

  /// Nothing proves whose these shares are, so only the user may claim them.
  Future<void> _offerUnownedShares() async {
    final uid = (await _nameLibrary())?.uid;
    if (uid == null || signedInUid() != uid) return;
    final ids = await _shares.invokeListMethod<String>('unowned') ?? [];
    final context = AppState.navigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    final offer = ids.where(_offered.add).toList();
    if (offer.isEmpty) return;
    final add = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        content: Text(context.l10n.unownedShares(offer.length)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.notNow),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.add),
          ),
        ],
      ),
    );
    // The dialog may outlive the session that was asked.
    if (add != true) return;
    var added = false;
    try {
      if ((await _nameLibrary())?.uid != uid || signedInUid() != uid) return;
      await _shares.invokeMethod<void>('adopt', offer);
      added = true;
    } catch (_) {
      _showError(currentAppLocalizations().somethingWentWrongTryAgain);
      rethrow;
    } finally {
      // The user wants them, so the next check must ask again.
      if (!added) _offered.removeAll(offer);
    }
    if (!_isAndroid) await checkPendingIntents();
  }

  void _onSignInChanged() {
    if (AuthService.postSignInState.value.status != PostSignInStatus.ready) {
      return;
    }
    unawaited(checkPendingIntents().catchError(_reportUnhandledShare));
  }

  /// Subscribe immediately; defer imports until startup completes [ready].
  void init({Future<void>? ready}) {
    if (!_supported) return;
    if (ready != null && !identical(ready, _ready)) {
      _ready = ready;
      final previous = _readyGate;
      final next = Completer<void>();
      _readyGate = next;
      if (!previous.isCompleted) previous.complete();
      unawaited(
        ready.then<void>(
          (_) {
            if (!next.isCompleted) next.complete();
          },
          onError: (Object error, StackTrace stack) {
            if (!next.isCompleted) next.completeError(error, stack);
          },
        ),
      );
    }
    if (_initialized) {
      AppLogger.log('[IntentHandler] Already initialized, skipping');
      unawaited(checkPendingIntents().catchError(_reportUnhandledShare));
      return;
    }

    AppLogger.log('[IntentHandler] Initializing intent handlers');
    _initialized = true;
    AuthService.postSignInState.addListener(_onSignInChanged);

    // Listen for files shared while app is running
    _intentDataStreamSubscription = _sharingIntent.getMediaStream().listen(
      (files) {
        AppLogger.log(
          '[IntentHandler] Stream received ${files.length} file(s)',
        );
        unawaited(handleSharedFiles(files).catchError(_reportUnhandledShare));
      },
      onError: (err) {
        AppLogger.error('[IntentHandler] Error receiving shared files', err);
        if (err is PlatformException && err.code == 'share_unavailable') {
          _reportRejectedShare(err);
        }
      },
    );

    // Check for files shared when app was closed
    unawaited(checkPendingIntents().catchError(_reportUnhandledShare));
  }

  /// Check for pending intents - call this when app resumes
  Future<void> checkPendingIntents() async {
    if (!_supported || !_initialized) return;

    AppLogger.log('[IntentHandler] Checking for pending intents on resume');
    await _checkInitialIntent();
  }

  Future<void> _waitUntilReady() async {
    while (true) {
      final gate = _readyGate;
      // A remounted startup owner can replace an abandoned readiness future.
      await gate.future;
      if (identical(gate, _readyGate)) return;
    }
  }

  void _reportRejectedShare([PlatformException? error]) {
    unawaited(
      _waitUntilReady()
          .then((_) {
            if (_initialized) _showError(_rejectionMessage(error));
          })
          .catchError(_reportUnhandledShare),
    );
  }

  // The native side reports only these reasons; anything else is unspecific.
  String _rejectionMessage(Object? error) {
    final l10n = currentAppLocalizations();
    if (error is! PlatformException || error.code != 'share_unavailable') {
      return l10n.couldNotOpenFile;
    }
    final rejected = error.details;
    return switch (error.message) {
      'too_large' => l10n.sharedFilesTooLarge,
      'queue_full' => l10n.sharesNotAdded(
        rejected is int && rejected > 0 ? rejected : 1,
      ),
      _ => l10n.couldNotOpenFile,
    };
  }

  void _reportUnhandledShare(Object error, StackTrace stack) {
    AppLogger.error(
      '[IntentHandler] Could not process shared content',
      error,
      stack,
    );
  }

  /// Check if app was opened with shared content
  Future<void> _checkInitialIntent() {
    _checkAgain = true;
    return _initialIntentCheck ??= _drainInitialIntents().whenComplete(() {
      _initialIntentCheck = null;
    });
  }

  Future<void> _drainInitialIntents() async {
    while (_checkAgain) {
      _checkAgain = false;
      await _readInitialIntent();
    }
  }

  Future<void> _readInitialIntent() async {
    await _waitUntilReady();
    if (defaultTargetPlatform == TargetPlatform.iOS && !_inboxUnavailable) {
      try {
        await _importing(() async {
          if (!await _libraryIsUsable()) return;
          await (importIosImages ?? _iosInbox.importPending)();
        });
      } catch (error, stack) {
        if (error is PlatformException &&
            error.code == 'image_share_unavailable') {
          _inboxUnavailable = true;
        }
        AppLogger.error(
          '[IntentHandler] Image inbox unavailable',
          error,
          stack,
        );
      }
    }
    try {
      if (_isAndroid) await _nameLibrary();
      // Check for shared files
      final sharedFiles = List<SharedMediaFile>.of(
        await _sharingIntent.getInitialMedia(),
      );
      if (sharedFiles.isNotEmpty) {
        AppLogger.log(
          '[IntentHandler] App opened with ${sharedFiles.length} shared file(s)',
        );
        // Reset the intent so it doesn't trigger again
        await _sharingIntent.reset();
        await handleSharedFiles(sharedFiles);
      }
    } catch (e) {
      AppLogger.error('[IntentHandler] Error checking initial intent', e);
      _showError(_rejectionMessage(e));
    }
    if (_isAndroid || !_inboxUnavailable) {
      unawaited(_offerUnownedShares().catchError(_reportUnhandledShare));
    }
  }

  /// Handle one share, grouping its images into a single note.
  Future<void> handleSharedFiles(List<SharedMediaFile> files) {
    final batch = List<SharedMediaFile>.of(files);
    final id = _androidShareId(batch);
    if (id == null && _queuedShares >= _maxQueuedShares) {
      AppLogger.log('[IntentHandler] Share queue is full');
      if (!_queueFullReported) _reportRejectedShare();
      _queueFullReported = true;
      return Future.value();
    }
    _queuedShares++;
    final result = _sharedFilesTail.then((_) async {
      try {
        await _waitUntilReady();
        if (id == null) {
          await _handleSharedFiles(batch, null);
        } else {
          await _importing(() => _importAndroidShare(id, batch));
        }
      } finally {
        _queuedShares--;
        _queueFullReported = false;
      }
    });
    // Initial intents and stream events share one queue. A failed batch must
    // not block later shares or allow multiple image decoders to overlap.
    _sharedFilesTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  // Our Android plugin passes its store's id in this otherwise iOS-only field.
  static String? _androidShareId(List<SharedMediaFile> files) =>
      _isAndroid && files.isNotEmpty ? files.first.message : null;

  /// Android keeps a share on disk until it is completed here, and offers it
  /// again after process death or a failed import.
  Future<void> _importAndroidShare(
    String id,
    List<SharedMediaFile> files,
  ) async {
    if (!await _libraryIsUsable()) {
      // Failing here would use up the share's attempts.
      await _androidShares.invokeMethod<void>('retry', id);
      return;
    }
    final attempt = await _androidShares.invokeMethod<int>('begin', id);
    // Already completed, for example by the engine this one replaced.
    if (attempt == null) return;
    // Another account's share. It stays stored until that account returns.
    if (attempt == 0) return;
    var finished = attempt > _maxImportAttempts;
    if (finished) {
      // Earlier attempts ended without reaching an error, such as in a crash.
      _showError(currentAppLocalizations().couldNotOpenFile);
    } else {
      finished =
          await _handleSharedFiles(files, id) || attempt == _maxImportAttempts;
    }
    // Sign-out deletes this library and any note just saved in it, so the share
    // must outlive it. The share id prevents a second note if sign-out fails.
    final outcome = _signOut != null
        ? 'interrupt'
        : finished
        ? 'complete'
        : 'retry';
    await _androidShares.invokeMethod<void>(outcome, id);
  }

  /// Returns false when nothing was saved but the same files may still import
  /// later. Invalid content was reported and cannot succeed by retrying.
  Future<bool> _handleSharedFiles(
    List<SharedMediaFile> files,
    String? shareId,
  ) async {
    if (files.isEmpty) {
      AppLogger.log('[IntentHandler] No files received');
      return true;
    }
    var finished = true;

    AppLogger.log('[IntentHandler] Processing ${files.length} shared file(s)');

    final images = files
        .where((file) => !_isDeepLinkUri(file.path))
        .where(SharedImageNoteService.isImage)
        .toList();
    if (images.isNotEmpty) {
      _setImageImportBusy(true);
      try {
        if (!await _isImported(shareId)) {
          final note = await _imageNotes.create(
            images,
            shareId: shareId,
            isCancelled: () => _signOut != null,
          );
          if (_signOut == null) _openImageNote(note);
        }
      } on SharedImageImportCancelled {
        AppLogger.log('[IntentHandler] Image import stopped for sign-out');
        finished = false;
      } catch (error, stackTrace) {
        final cause = error is SharedImageImportException ? error.cause : error;
        final saved = await _wasSavedMeanwhile(shareId);
        finished = saved || cause is FormatException;
        AppLogger.error(
          '[IntentHandler] Error creating shared image note',
          error,
          stackTrace,
        );
        if (!saved) _showImageError(error);
      } finally {
        _setImageImportBusy(false);
      }
    }

    final imagePaths = images.map((image) => image.path).toSet();
    for (final file in files) {
      if (imagePaths.contains(file.path)) continue;
      try {
        final path = file.path;
        final type = file.type;
        final mimeType = file.mimeType;

        AppLogger.log('[IntentHandler] Type: $type, MimeType: $mimeType');

        // Skip deep link URIs (betterkeep://, http://, https://) - these are handled by app_links
        if (_isDeepLinkUri(path)) {
          AppLogger.log('[IntentHandler] Skipping deep link URI: $path');
          continue;
        }

        // Handle shared text (from text selection or share menu)
        if (type == SharedMediaType.text) {
          AppLogger.log('[IntentHandler] Handling shared text');
          if (!await _createNoteFromSharedText(path, shareId)) finished = false;
          continue;
        }

        // Check if it's a text or markdown file (by extension or mime type)
        if (!_isTextOrMarkdownFile(path, mimeType)) {
          AppLogger.log('[IntentHandler] Skipping non-text file: $path');
          _showFileError(_SharedFileFailure.unsupportedType);
          continue;
        }

        // Read file content
        final result = await _readFile(path);
        if (result.failure != null) {
          AppLogger.log('[IntentHandler] ${result.failure!.name}: $path');
          _showFileError(result.failure!);
          continue;
        }

        final fileContent = result.content;
        if (fileContent == null || fileContent.isEmpty) {
          AppLogger.log('[IntentHandler] File is empty: $path');
          _showFileError(_SharedFileFailure.empty);
          continue;
        }

        // Extract filename
        final fileName = path.split('/').last;
        final isMarkdown = _isMarkdownFile(path);

        // Navigate to preview page
        _navigateToPreview(
          fileName: fileName,
          content: fileContent,
          isMarkdown: isMarkdown,
          labelName: Label.sharedFileLabelName,
        );
      } catch (e) {
        AppLogger.error('[IntentHandler] Error processing file', e);
        _showFileError(_SharedFileFailure.openFailed);
      }
    }
    return finished;
  }

  // The share id is the note's sync identity, which is unique in the database.
  // A note that has it was saved before its share could be completed.
  Future<bool> _isImported(String? shareId) async =>
      shareId != null && await Note.findBySyncId(shareId) != null;

  // An engine being replaced can store the same share first. The unique index
  // then rejects the second note, which is not a failure.
  Future<bool> _wasSavedMeanwhile(String? shareId) async {
    try {
      return await _isImported(shareId);
    } catch (_) {
      return false;
    }
  }

  static void _openImageEditor(Note note) {
    final navigator = AppState.navigatorKey.currentState;
    if (navigator == null || !navigator.mounted) return;
    unawaited(
      navigator.push<void>(
        MaterialPageRoute(builder: (_) => NoteEditor(note: note)),
      ),
    );
  }

  void _showImageError(Object error) {
    final l10n = currentAppLocalizations();
    if (error is SharedImagePathCollision) {
      _showError(l10n.sharedImageNamesConflict);
      return;
    }
    _showError(
      error is SharedImageImportException
          ? l10n.sharedImageImportFailed(error.fileName)
          : l10n.failedToCreateImageNote,
    );
  }

  /// Create a note directly from shared text (silently saves)
  Future<bool> _createNoteFromSharedText(
    String sharedText,
    String? shareId,
  ) async {
    sharedText = sharedText.trim();
    if (sharedText.isEmpty) {
      AppLogger.log('[IntentHandler] Shared text is empty');
      return true;
    }

    try {
      if (await _isImported(shareId)) return true;
      // Create Quill Delta for plain text
      final delta = <Map<String, dynamic>>[];

      // Add content
      delta.add({'insert': "\n$sharedText\n"});

      // Get or create the "Shared Text" system label
      final label = await Label.getOrCreateSystemLabel(
        Label.sharedTextLabelName,
      );

      // Create and save the note with the system label
      final note = Note(
        syncId: shareId,
        title: '',
        content: json.encode(delta),
        plainText: sharedText,
        labels: label.name,
      );
      if (await note.save() < 0) {
        throw StateError('Failed to save shared text');
      }

      AppLogger.log(
        '[IntentHandler] Created note from shared text: ${note.id}',
      );

      // Show confirmation
      _showSuccess(currentAppLocalizations().noteSaved);
      return true;
    } catch (e) {
      AppLogger.error(
        '[IntentHandler] Error creating note from shared text',
        e,
      );
      if (await _wasSavedMeanwhile(shareId)) return true;
      _showError(currentAppLocalizations().failedSaveNote);
      return false;
    }
  }

  /// Check if the file is a markdown file
  bool _isMarkdownFile(String path) {
    final lowerPath = path.toLowerCase();
    return lowerPath.endsWith('.md') || lowerPath.endsWith('.markdown');
  }

  /// Check if the path is a deep link URI (not a file)
  bool _isDeepLinkUri(String path) {
    final lowerPath = path.toLowerCase();
    // Skip custom scheme deep links and web URLs
    return lowerPath.startsWith('betterkeep://') ||
        lowerPath.startsWith('http://') ||
        lowerPath.startsWith('https://');
  }

  /// Check if the file is a text or markdown file
  bool _isTextOrMarkdownFile(String path, String? mimeType) {
    final lowerPath = path.toLowerCase();
    final hasTextExtension =
        lowerPath.endsWith('.txt') ||
        lowerPath.endsWith('.md') ||
        lowerPath.endsWith('.markdown');

    // Also check mime type for content:// URIs where extension might not be available
    final hasTextMimeType =
        mimeType != null &&
        (mimeType.startsWith('text/') ||
            mimeType == 'application/octet-stream');

    return hasTextExtension || hasTextMimeType;
  }

  /// Read file content as string
  Future<_FileReadResult> _readFile(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) {
        return const _FileReadResult(failure: _SharedFileFailure.notFound);
      }

      // Check file size (limit to 5MB for safety)
      final fileSize = await file.length();
      if (fileSize > 5 * 1024 * 1024) {
        AppLogger.log('[IntentHandler] File too large: $fileSize bytes');
        return const _FileReadResult(failure: _SharedFileFailure.tooLarge);
      }

      final content = await file.readAsString();
      return _FileReadResult(content: content);
    } catch (e) {
      AppLogger.error('[IntentHandler] Error reading file: $path', e);
      return const _FileReadResult(failure: _SharedFileFailure.readFailed);
    }
  }

  /// Show error message to user
  void _showError(String message) {
    final scaffoldMessenger = AppState.scaffoldMessengerKey.currentState;
    if (scaffoldMessenger != null) {
      scaffoldMessenger.showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 4),
        ),
      );
    }
  }

  void _showFileError(_SharedFileFailure failure) {
    final l10n = currentAppLocalizations();
    final message = switch (failure) {
      _SharedFileFailure.unsupportedType => l10n.unsupportedTextFile,
      _SharedFileFailure.empty => l10n.sharedFileEmpty,
      _SharedFileFailure.notFound => l10n.fileNotFound,
      _SharedFileFailure.tooLarge => l10n.fileTooLarge,
      _SharedFileFailure.readFailed => l10n.couldNotReadFile,
      _SharedFileFailure.openFailed => l10n.couldNotOpenFile,
    };
    _showError(message);
  }

  /// Show success message to user
  void _showSuccess(String message) {
    final scaffoldMessenger = AppState.scaffoldMessengerKey.currentState;
    if (scaffoldMessenger != null) {
      scaffoldMessenger.showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  /// Navigate to the content preview page
  void _navigateToPreview({
    required String fileName,
    required String content,
    required bool isMarkdown,
    String? labelName,
  }) {
    final context = AppState.navigatorKey.currentContext;
    if (context != null && context.mounted) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (context) => ContentPreviewPage(
            title: fileName,
            content: content,
            isMarkdown: isMarkdown,
            labelName: labelName,
          ),
        ),
      );
    } else {
      AppLogger.log('[IntentHandler] Cannot navigate - context not available');
      _showFileError(_SharedFileFailure.openFailed);
    }
  }

  /// Dispose of subscriptions
  void dispose() {
    _intentDataStreamSubscription?.cancel();
    AuthService.postSignInState.removeListener(_onSignInChanged);
    _initialized = false;
  }
}

/// Result class for file reading operation
class _FileReadResult {
  final String? content;
  final _SharedFileFailure? failure;

  const _FileReadResult({this.content, this.failure});
}

enum _SharedFileFailure {
  unsupportedType,
  empty,
  notFound,
  tooLarge,
  readFailed,
  openFailed,
}
