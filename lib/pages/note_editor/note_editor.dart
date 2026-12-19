import 'dart:async';
import 'dart:convert';

import 'package:better_keep/services/iphone_duo.dart';
import 'package:better_keep/components/duo_safe_area.dart';
import 'package:better_keep/components/quill_input_semantics.dart';
import 'package:better_keep/pages/home/note_pane.dart';
import 'package:better_keep/pages/note_editor/embeds/note_embed_builders.dart';
import 'package:better_keep/pages/note_editor/embeds/note_embed_editing.dart';
import 'package:better_keep/models/note_table.dart';
import 'package:better_keep/services/attachment_repair_coordinator.dart';
import 'package:better_keep/components/bubble_menu.dart';
import 'package:better_keep/config.dart';
import 'package:better_keep/dialogs/audio_recorder_dialog.dart';
import 'package:better_keep/dialogs/attachment_commit_dialog.dart';
import 'package:better_keep/dialogs/checkbox_cascade_dialog.dart';
import 'package:better_keep/dialogs/export_dialog.dart';
import 'package:better_keep/dialogs/paste_dialog.dart';
import 'package:better_keep/dialogs/share_note_dialog.dart';
import 'package:better_keep/dialogs/snackbar.dart';
import 'package:better_keep/models/note_attachment.dart';
import 'package:better_keep/models/note_image.dart';
import 'package:better_keep/models/rich_checklist.dart';
import 'package:better_keep/models/sketch.dart';
import 'package:better_keep/pages/checklist_editor/rich_checklist_editor.dart';
import 'package:better_keep/pages/content_preview_page.dart';
import 'package:better_keep/pages/note_editor/checklist_caret_prompt_controller.dart';
import 'package:better_keep/pages/note_editor/note_editor_action_service.dart';
import 'package:better_keep/pages/note_editor/note_editor_app_bar.dart';
import 'package:better_keep/pages/note_editor/note_editor_toolbar.dart';
import 'package:better_keep/pages/note_editor/note_find_bar.dart';
import 'package:better_keep/pages/note_editor/note_find_controller.dart';
import 'package:better_keep/pages/note_editor/note_search_highlighter.dart';
import 'package:better_keep/pages/sketch_page.dart';
import 'package:better_keep/services/camera_capture.dart';
import 'package:better_keep/services/camera_detection.dart';
import 'package:better_keep/services/checklist_delta_codec.dart';
import 'package:better_keep/services/checkbox_service.dart';
import 'package:better_keep/services/due_reminder_presenter.dart';
import 'package:better_keep/services/image_attachment_preparation_service.dart';
import 'package:better_keep/services/lock_draft_store.dart';
import 'package:better_keep/services/monetization/monetization.dart';
import 'package:better_keep/services/note_content_merge.dart';
import 'package:better_keep/services/note_search_delta_composer.dart';
import 'package:better_keep/services/note_search_service.dart';
import 'package:better_keep/services/reminder_schedule_result_presenter.dart';
import 'package:better_keep/services/review_prompt_service.dart';
import 'package:better_keep/ui/paywall/paywall.dart';
import 'package:better_keep/utils/logger.dart';
import 'package:better_keep/utils/quill_config.dart';
import 'package:better_keep/utils/quill_vertical_selection_action.dart';
import 'package:better_keep/utils/utils.dart';
import 'package:better_keep/utils/l10n_helper.dart';
import 'package:better_keep/components/note_attachments_carousel.dart';
import 'package:better_keep/components/note_audio_player.dart';
import 'package:better_keep/dialogs/color_picker.dart';
import 'package:better_keep/dialogs/labels.dart';
import 'package:better_keep/dialogs/lock_note_dialog.dart';
import 'package:better_keep/dialogs/reminder.dart';
import 'package:better_keep/models/base_model.dart';
import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/reminder.dart';
import 'package:better_keep/models/note_recording.dart';
import 'package:better_keep/state.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:flutter_quill/quill_delta.dart';
import 'package:image_picker/image_picker.dart';
import 'package:metadata_fetch/metadata_fetch.dart';
import 'package:path/path.dart' as path;
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

/// Lets the owner of a [NoteEditor] close it as its back button would.
class NoteEditorHandle {
  Future<bool> Function()? _close;

  bool get isAttached => _close != null;

  /// Saves and pops the editor. False if it is still open, because it could not
  /// be saved or has not been built.
  Future<bool> close() async => await _close?.call() ?? false;
}

class NoteEditor extends StatefulWidget {
  final Note? note;
  final bool autoFocus;
  final bool deleteIfUnchanged;
  final ImageAttachmentPreparationService? imageAttachmentPreparationService;
  final NoteEditorHandle? handle;
  const NoteEditor({
    super.key,
    this.note,
    this.autoFocus = false,
    this.deleteIfUnchanged = false,
    this.imageAttachmentPreparationService,
    this.handle,
  });

  @override
  State<NoteEditor> createState() => _NoteEditorState();
}

@immutable
class _ChecklistPopupGeometry {
  const _ChecklistPopupGeometry({
    required this.left,
    required this.top,
    required this.width,
  });

  final double left;
  final double top;
  final double width;
}

class _NoteEditorState extends State<NoteEditor>
    with WidgetsBindingObserver, TickerProviderStateMixin {
  static final Map<String, Metadata> _metadataCache = {};
  static const int _maxCacheSize = 10;
  static const double _checklistPopupMaxWidth = 280;
  static const double _checklistPopupHeight = 40;
  static const double _checklistPopupIconSize = 18;
  static const double _checklistPopupHorizontalPadding = 12;
  static const double _checklistPopupSpacing = 8;
  static const double _checklistPopupScreenInset = 8;
  static const double _checklistPopupCaretGap = 8;
  static const Duration _checklistPopupAutoHideDuration = Duration(seconds: 3);

  StreamSubscription? _changesSubscription;
  String? _linkUrl;
  Timer? _changeTimer;
  Timer? _checklistEligibilityTimer;
  Timer? _checklistLayoutRetryTimer;
  Timer? _checklistPopupAutoHideTimer;
  final Set<String> _shownDueReminderOccurrences = <String>{};
  final ChecklistDeltaCodec _checklistDeltaCodec = ChecklistDeltaCodec();
  final ChecklistCaretPromptController _checklistPromptController =
      ChecklistCaretPromptController();
  final ValueNotifier<({int checked, int total})> _checklistProgress =
      ValueNotifier((checked: 0, total: 0));
  Future<void> _saveTail = Future<void>.value();
  Future<void>? _pendingLockOperation;
  Future<void>? _pendingLockRemovalOperation;
  String? _pendingLockPin;
  bool _choosingLockPin = false;
  String? _lockDraftId;
  bool _isLockQueued = false;
  bool _isLockRemovalQueued = false;
  bool _isClosing = false;
  bool _allowPop = false;
  Future<bool>? _closing;

  /// Whether another page is open beside this note, and makes it read-only.
  bool _hasPageBeside = false;
  bool _isReference = false;

  /// Where editing resumes once that page has closed.
  ({bool inTitle, int? offset})? _resumeAt;
  QuillController? _preview;
  final ValueNotifier<bool> _previewWanted = ValueNotifier(false);
  Metadata? _linkMetadata;
  bool _isLoadingMetadata = false;

  final ScrollController _quillScrollController = ScrollController();
  final ScrollController _carouselScrollController = ScrollController();
  final ScrollController _toolbarScrollController = ScrollController();
  final Map<String, GlobalKey> _audioPlayerKeys = {};
  final GlobalKey<EditorState> _editorKey = GlobalKey<EditorState>();
  final GlobalKey _editorStackKey = GlobalKey();
  final FocusNode _checklistPopupFocusNode = FocusNode(
    debugLabel: 'Open checklist view',
  );
  late final Note _note;
  late FocusNode _focusNode;
  late FocusNode _titleFocusNode;
  late TextEditingController _titleController;
  late QuillController _controller;
  final _embedEditing = NoteEmbedEditing();
  QuillVerticalSelectionAction? _verticalSelectionAction;
  late final NoteFindController _findController;
  late Color _backgroundColor;
  int _noteSearchRevision = 0;
  bool _isKeyboardVisible = false;
  String? _initialDraftContent;
  // Compare editor snapshots with each other: opening a stored delta can
  // normalize it without the user editing anything.
  String? _savedEditorContent;
  String? _baseStoredContent;
  bool _savedAsCopy = false;
  bool _savingAsCopy = false;

  bool get _cannotEditAfterRecovery => _savedAsCopy || _savingAsCopy;

  bool get _cannotEdit =>
      _cannotEditAfterRecovery || _note.readOnly || _note.trashed;
  String? _baseStoredTitle;

  // The latest editor text in the database and how many captures existed when
  // it was stored. A queued save captured before that does not derive from its
  // own base any more.
  int _captures = 0;
  ({_NoteEditorSaveSnapshot snapshot, int captures})? _lastStored;
  bool _storedMergeQueued = false;
  bool _storedMergeAdoptsMetadata = false;
  bool _checklistLayoutSyncScheduled = false;
  _ChecklistPopupGeometry? _checklistPopupGeometry;
  Duration _checklistPopupAutoHideRemaining = _checklistPopupAutoHideDuration;
  DateTime? _checklistPopupAutoHideStartedAt;
  bool _isChecklistPopupHovered = false;
  bool _isChecklistPopupPressed = false;

  // Checkbox cascade/bubble handling
  final CheckboxService _checkboxService = CheckboxService();
  bool _isApplyingCheckboxChanges = false;
  bool _isHandlingCheckboxChange =
      false; // Prevent re-entry while dialog is showing
  // Track offsets that were auto-updated via bubble-up (skip cascade for these)
  final Set<int> _bubbleUpdatedOffsets = {};
  // Track whether to show the attachment FAB (delayed to prevent gesture interruption)
  bool _showAttachmentFab = true;
  // Timers for scroll-to-caret (cancelled on dispose or new scroll request)
  final List<Timer> _scrollTimers = [];

  /// Handles keyboard events to block formatting shortcuts when editing title
  /// and to handle Backspace at start of content to move focus to title
  KeyEventResult _handleKeyPressed(FocusNode node, KeyEvent event) {
    if (_embedEditing.focusNode?.hasFocus ?? false) {
      return KeyEventResult.ignored;
    }
    // Only intercept key down events
    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    // Handle Backspace at start of content
    if (event.logicalKey == LogicalKeyboardKey.backspace) {
      final selection = _controller.selection;
      if (selection.start == 0 && selection.end == 0) {
        final document = _controller.document;
        final docLength = document.length;

        // Check if document is empty (only contains the trailing newline)
        if (docLength <= 1) {
          // Document is empty, move focus to title at end
          _titleFocusNode.requestFocus();
          _titleController.selection = TextSelection.collapsed(
            offset: _titleController.text.length,
          );
          return KeyEventResult.handled;
        }

        // Check if first line is empty (starts with newline)
        final plainText = document.toPlainText();
        final firstChar = plainText.isNotEmpty ? plainText[0] : '';
        if (firstChar == '\n') {
          // First line is empty, delete it and stay in editor
          _controller.replaceText(0, 1, '', null);
          _controller.updateSelection(
            const TextSelection.collapsed(offset: 0),
            ChangeSource.local,
          );
          return KeyEventResult.handled;
        }

        // First line has content, move focus to title at end
        _titleFocusNode.requestFocus();
        _titleController.selection = TextSelection.collapsed(
          offset: _titleController.text.length,
        );
        return KeyEventResult.handled;
      }
    }

    // Check if we're editing the title
    if (!_titleFocusNode.hasFocus) return KeyEventResult.ignored;

    // Check for formatting shortcuts (Cmd/Ctrl + B, I, U)
    final isMetaPressed =
        HardwareKeyboard.instance.isMetaPressed ||
        HardwareKeyboard.instance.isControlPressed;

    if (isMetaPressed) {
      final key = event.logicalKey;
      // Block bold (Cmd+B), italic (Cmd+I), underline (Cmd+U)
      if (key == LogicalKeyboardKey.keyB ||
          key == LogicalKeyboardKey.keyI ||
          key == LogicalKeyboardKey.keyU) {
        return KeyEventResult.handled;
      }
    }

    return KeyEventResult.ignored;
  }

  KeyEventResult? _handleEditorKey(KeyEvent event, Node? _) {
    final action = _verticalSelectionAction;
    if (action == null ||
        (event is! KeyDownEvent && event is! KeyRepeatEvent)) {
      return null;
    }

    final keyboard = HardwareKeyboard.instance;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (keyboard.isAltPressed ||
          keyboard.isControlPressed ||
          keyboard.isMetaPressed ||
          keyboard.isShiftPressed ||
          _findController.isOpen ||
          _checklistPromptController.state.isVisible) {
        return null;
      }
      return action.dismissSelectionFromKeyboard()
          ? KeyEventResult.handled
          : null;
    }

    if (keyboard.isAltPressed ||
        keyboard.isControlPressed ||
        keyboard.isMetaPressed) {
      return null;
    }
    final forward = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => false,
      LogicalKeyboardKey.arrowDown => true,
      _ => null,
    };
    if (forward == null) return null;
    final handled = action.invokeFromKeyboard(
      forward: forward,
      extendSelection: keyboard.isShiftPressed,
    );
    return handled ? KeyEventResult.handled : null;
  }

  /// Handles Enter key pressed in title field.
  /// Moves focus to the Quill content editor at the start.
  void _handleTitleEnterPressed() {
    _focusNode.requestFocus();
    _controller.updateSelection(
      const TextSelection.collapsed(offset: 0),
      ChangeSource.local,
    );
  }

  void _focusEditorAtEnd() {
    if (_cannotEdit || !_focusNode.canRequestFocus) return;
    final last = _controller.document
        .queryChild(_controller.document.length - 1)
        .node;
    if (last is Line &&
        last.childCount == 1 &&
        last.children.first is Embed &&
        (last.children.first as Embed).value.type == NoteTableData.type) {
      _controller.replaceText(_controller.document.length - 1, 0, '\n', null);
    }
    final endOffset = _controller.document.length - 1;
    _controller.updateSelection(
      TextSelection.collapsed(offset: endOffset),
      ChangeSource.local,
    );
    _focusNode.requestFocus();
  }

  GestureRecognizer? _buildDesktopLinkRecognizer(
    Attribute attribute,
    Leaf leaf,
  ) {
    if (attribute.key != Attribute.link.key) return null;
    return TapGestureRecognizer()
      ..onTapUp = (details) => _focusDesktopLink(details, leaf);
  }

  void _focusDesktopLink(TapUpDetails details, Leaf leaf) {
    if (_cannotEdit || !_focusNode.canRequestFocus) return;
    final range = getLinkRange(leaf);
    final editorState = _editorKey.currentState;
    final tappedOffset = editorState == null
        ? range.start
        : editorState.renderEditor
              .getPositionForOffset(details.globalPosition)
              .offset;
    final selectionOffset = tappedOffset
        .clamp(range.start, range.end - 1)
        .toInt();
    final selection = TextSelection.collapsed(offset: selectionOffset);
    final selectionChanged = _controller.selection != selection;
    _controller.updateSelection(selection, ChangeSource.local);
    _focusNode.requestFocus();
    // updateSelection does not notify listeners when the caret was already at
    // this offset, but a link click must still refresh the preview.
    if (!selectionChanged) _didChangeSelection();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.handle?._close = _closeEditor;
    if (widget.note == null) {
      _note = Note(content: '');
    } else {
      _note = widget.note!;
    }

    _focusNode = FocusNode(canRequestFocus: true);
    _titleFocusNode = FocusNode(canRequestFocus: true);
    _backgroundColor = _note.color;

    final initial = NoteEditorContent.parse(
      _note.content,
      fallbackTitle: _note.title,
    );
    final initialTitle = initial.title;
    final document = Document.fromJson(initial.body);

    // Register custom rules to handle heading reset on new lines before headings
    document.setCustomRules(customQuillRules);

    _titleController = TextEditingController(text: initialTitle);

    _controller = NoteEditorController(
      readOnly: _cannotEdit,
      document: document,
      selection: TextSelection.collapsed(offset: document.length - 1),
    );
    _verticalSelectionAction = QuillVerticalSelectionAction(
      controller: _controller,
      editorKey: _editorKey,
      focusNode: _focusNode,
    );
    _findController = NoteFindController(
      snapshot: _captureFindSnapshot,
      onMatchActivated: _activateFindMatch,
      currentRevision: () => _noteSearchRevision,
    );
    _findController.addListener(_onFindChanged);
    _updateChecklistProgress();
    _refreshChecklistEligibility(rebuild: false);

    _savedEditorContent = _note.content;
    if (_note.id != null || widget.deleteIfUnchanged) {
      final initialSnapshot = _captureSaveSnapshot();
      if (_note.id != null) {
        _savedEditorContent = initialSnapshot.content;
        _baseStoredContent = _note.content ?? '';
        _baseStoredTitle = _note.title;
      }
      if (widget.deleteIfUnchanged) {
        _initialDraftContent = initialSnapshot.content;
      }
    }

    _embedEditing.rootController = _controller;
    _embedEditing.addListener(_onEmbedFocusChanged);
    _controller.addListener(_didChangeSelection);
    _changesSubscription = _controller.changes.listen(
      _controllerChangesListener,
    );

    // Add title change listener for auto-save
    _titleController.addListener(() {
      _scheduleAutosave();
    });

    _focusNode.addListener(_focusListener);
    _titleFocusNode.addListener(_titleFocusListener);
    _checklistPopupFocusNode.addListener(_checklistPopupFocusListener);
    _checklistPromptController.addListener(_onChecklistPromptChanged);
    HardwareKeyboard.instance.addHandler(_handleChecklistPopupHardwareKey);
    HardwareKeyboard.instance.addHandler(_handleFindHardwareKey);
    _checklistPromptController.updateInteraction(
      hasFocus: _hasChecklistPromptFocus,
      hasCollapsedSelection: _hasCollapsedChecklistSelection,
    );
    _quillScrollController.addListener(_requestChecklistPopupLayout);
    _note.sub("changed", _onNoteChanged);
    if (AppState.get('db') != null) {
      _attachmentRepairScope = AttachmentRepairCoordinator.instance.capture(
        AppState.db,
      );
    }
    _attachmentRepairSubscription = AttachmentRepairCoordinator.instance.repairs
        .listen(_onAttachmentRepaired);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_showOverdueReminderDialogIfNeeded());
      _queueStoredMerge();
    });
  }

  void _titleFocusListener() {
    if (!mounted) {
      return;
    }

    if (_titleFocusNode.hasFocus) {
      setState(() {
        _showAttachmentFab = true;
      });
    }
  }

  void _focusListener() {
    if (!mounted) {
      return;
    }

    _checklistPromptController.updateInteraction(
      hasFocus: _hasChecklistPromptFocus,
      hasCollapsedSelection: _hasCollapsedChecklistSelection,
    );
    if (_focusNode.hasFocus) {
      if (_focusNode.hasPrimaryFocus) {
        _embedEditing.release(_embedEditing.controller ?? _controller);
      }
      setState(() {
        _showAttachmentFab = false;
      });

      // Scroll to caret after toolbar animation completes
      _scrollToCaretAfterKeyboard();
    } else {
      _checklistLayoutRetryTimer?.cancel();
      setState(() {});
    }
    _scheduleChecklistPopupLayout();
  }

  void _onEmbedFocusChanged() {
    if (!mounted) return;
    setState(() {
      if (_embedEditing.controller != null) _showAttachmentFab = false;
    });
    _scrollToCaretAfterKeyboard();
  }

  bool get _hasEditorCaretFocus =>
      (_embedEditing.focusNode ?? _focusNode).hasPrimaryFocus;

  bool get _hasChecklistPromptFocus =>
      _focusNode.hasFocus || _checklistPopupFocusNode.hasFocus;

  void _checklistPopupFocusListener() {
    if (!mounted) return;
    _checklistPromptController.updateInteraction(
      hasFocus: _hasChecklistPromptFocus,
      hasCollapsedSelection: _hasCollapsedChecklistSelection,
    );
    if (_checklistPopupFocusNode.hasFocus) {
      _pauseChecklistPopupAutoHide();
    } else {
      _resumeChecklistPopupAutoHide();
    }
  }

  void _refreshChecklistEligibility({bool rebuild = true}) {
    _checklistPromptController.updateBlock(_checklistBlockAtCaret);
    if (rebuild && mounted) setState(() {});
    _scheduleChecklistPopupLayout(resetAttempts: false);
  }

  void _scheduleChecklistEligibilityRefresh() {
    _checklistEligibilityTimer?.cancel();
    _checklistEligibilityTimer = Timer(
      const Duration(milliseconds: 120),
      _refreshChecklistEligibility,
    );
  }

  bool get _hasCollapsedChecklistSelection =>
      _controller.selection.isValid && _controller.selection.isCollapsed;

  ChecklistBlockLookupResult? get _checklistBlockAtCaret {
    if (!_hasCollapsedChecklistSelection) return null;
    final lookup = _checklistDeltaCodec.findChecklistBlockAt(
      _controller.document,
      _controller.selection.baseOffset,
    );
    return lookup.isChecklistLine ? lookup : null;
  }

  void _onChecklistPromptChanged() {
    if (!mounted) return;
    if (!_checklistPromptController.state.isVisible) {
      _checklistPopupGeometry = null;
      _cancelChecklistPopupAutoHide();
      _isChecklistPopupHovered = false;
      _isChecklistPopupPressed = false;
    } else {
      _resumeChecklistPopupAutoHide();
    }
    setState(() {});
  }

  bool get _isChecklistPopupAutoHidePaused =>
      _isChecklistPopupHovered ||
      _isChecklistPopupPressed ||
      _checklistPopupFocusNode.hasFocus;

  void _restartChecklistPopupAutoHide() {
    _cancelChecklistPopupAutoHide();
    _resumeChecklistPopupAutoHide();
  }

  void _pauseChecklistPopupAutoHide() {
    final startedAt = _checklistPopupAutoHideStartedAt;
    if (startedAt != null) {
      final elapsed = DateTime.now().difference(startedAt);
      _checklistPopupAutoHideRemaining =
          elapsed >= _checklistPopupAutoHideRemaining
          ? Duration.zero
          : _checklistPopupAutoHideRemaining - elapsed;
    }
    _checklistPopupAutoHideTimer?.cancel();
    _checklistPopupAutoHideTimer = null;
    _checklistPopupAutoHideStartedAt = null;
  }

  void _resumeChecklistPopupAutoHide() {
    if (!_checklistPromptController.state.isVisible ||
        _isChecklistPopupAutoHidePaused ||
        _checklistPopupAutoHideTimer != null) {
      return;
    }
    if (_checklistPopupAutoHideRemaining <= Duration.zero) {
      _dismissChecklistPopupUntilNextEligibleTap();
      return;
    }
    _checklistPopupAutoHideStartedAt = DateTime.now();
    _checklistPopupAutoHideTimer = Timer(
      _checklistPopupAutoHideRemaining,
      _dismissChecklistPopupUntilNextEligibleTap,
    );
  }

  void _cancelChecklistPopupAutoHide() {
    _checklistPopupAutoHideTimer?.cancel();
    _checklistPopupAutoHideTimer = null;
    _checklistPopupAutoHideStartedAt = null;
    _checklistPopupAutoHideRemaining = _checklistPopupAutoHideDuration;
  }

  void _dismissChecklistPopupUntilNextEligibleTap() {
    _cancelChecklistPopupAutoHide();
    _isChecklistPopupHovered = false;
    _isChecklistPopupPressed = false;
    _checklistLayoutRetryTimer?.cancel();
    _checklistPopupGeometry = null;
    _checklistPromptController.dismissUntilNextEligibleTap();
  }

  void _setChecklistPopupHovered(bool hovered) {
    _isChecklistPopupHovered = hovered;
    if (hovered) {
      _pauseChecklistPopupAutoHide();
    } else {
      _resumeChecklistPopupAutoHide();
    }
  }

  void _setChecklistPopupPressed(bool pressed) {
    _isChecklistPopupPressed = pressed;
    if (pressed) {
      _pauseChecklistPopupAutoHide();
    } else {
      _resumeChecklistPopupAutoHide();
    }
  }

  bool _handleChecklistPopupHardwareKey(KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape &&
        _checklistPromptController.state.isVisible) {
      _dismissChecklistPopupUntilNextEligibleTap();
      return true;
    }
    return false;
  }

  bool _handleFindHardwareKey(KeyEvent event) {
    if (!mounted ||
        event is! KeyDownEvent ||
        !(ModalRoute.of(context)?.isCurrent ?? false)) {
      return false;
    }
    final keyboard = HardwareKeyboard.instance;
    final platform = Theme.of(context).platform;
    final applePlatform =
        platform == TargetPlatform.macOS || platform == TargetPlatform.iOS;

    if (event.logicalKey == LogicalKeyboardKey.keyF &&
        (keyboard.isControlPressed || keyboard.isMetaPressed)) {
      _openFind(
        showReplace:
            applePlatform && keyboard.isMetaPressed && keyboard.isAltPressed,
      );
      return true;
    }
    if (!applePlatform &&
        event.logicalKey == LogicalKeyboardKey.keyH &&
        keyboard.isControlPressed) {
      _openFind(showReplace: true);
      return true;
    }
    if (_findController.isOpen && event.logicalKey == LogicalKeyboardKey.f3) {
      if (keyboard.isShiftPressed) {
        _findController.previous();
      } else {
        _findController.next();
      }
      return true;
    }
    if (_findController.isOpen &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      _closeFind(true);
      return true;
    }
    return false;
  }

  void _scheduleChecklistPopupLayout({bool resetAttempts = true}) {
    if (!mounted) return;
    if (resetAttempts) _checklistPromptController.requestLayout();
    if (!_checklistPromptController.state.needsLayout ||
        _checklistLayoutSyncScheduled) {
      return;
    }
    _checklistLayoutSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checklistLayoutSyncScheduled = false;
      if (mounted) _syncChecklistPopupLayout();
    });
  }

  void _syncChecklistPopupLayout() {
    if (!_checklistPromptController.state.needsLayout) return;
    final geometry = _resolveChecklistPopupGeometry();
    if (geometry == null) {
      final shouldRetry = _checklistPromptController.markLayoutUnavailable();
      if (shouldRetry) {
        final attempt = _checklistPromptController.state.layoutAttempts;
        _checklistLayoutRetryTimer?.cancel();
        _checklistLayoutRetryTimer = Timer(
          Duration(milliseconds: 16 + (attempt * 24)),
          () => _scheduleChecklistPopupLayout(resetAttempts: false),
        );
      }
      return;
    }
    _checklistPopupGeometry = geometry;
    _checklistLayoutRetryTimer?.cancel();
    _checklistPromptController.markLayoutReady();
  }

  void _requestChecklistPopupLayout() {
    _scheduleChecklistPopupLayout();
  }

  TextStyle get _checklistPopupTextStyle =>
      Theme.of(context).textTheme.labelLarge ??
      const TextStyle(fontSize: 14, fontWeight: FontWeight.w500);

  _ChecklistPopupGeometry? _resolveChecklistPopupGeometry() {
    final editorState = _editorKey.currentState;
    final stackRenderObject = _editorStackKey.currentContext
        ?.findRenderObject();
    if (editorState == null ||
        !_checklistPromptController.state.needsLayout ||
        stackRenderObject is! RenderBox ||
        !stackRenderObject.attached ||
        !stackRenderObject.hasSize) {
      return null;
    }

    try {
      final renderEditor = editorState.renderEditor;
      final selection = _controller.selection;
      if (!renderEditor.attached ||
          !selection.isValid ||
          !selection.isCollapsed) {
        return null;
      }
      final caretRect = renderEditor.getLocalRectForCaret(
        TextPosition(offset: selection.baseOffset),
      );
      final caretTop = stackRenderObject.globalToLocal(
        renderEditor.localToGlobal(caretRect.topLeft),
      );
      final media = MediaQuery.of(context);
      final sides = isIPhoneDuo ? media.padding : EdgeInsets.zero;
      final availableWidth =
          stackRenderObject.size.width -
          sides.horizontal -
          (_checklistPopupScreenInset * 2);
      if (availableWidth < 120) return null;
      final popupMaxWidth = availableWidth
          .clamp(0.0, _checklistPopupMaxWidth)
          .toDouble();
      const chromeWidth =
          (_checklistPopupHorizontalPadding * 2) +
          _checklistPopupIconSize +
          _checklistPopupSpacing;
      final textPainter = TextPainter(
        text: TextSpan(
          text: context.l10n.openChecklistView,
          style: _checklistPopupTextStyle,
        ),
        textDirection: Directionality.of(context),
        textScaler: media.textScaler,
        maxLines: 1,
      )..layout(maxWidth: popupMaxWidth - chromeWidth);
      final textWidth = textPainter.width;
      textPainter.dispose();
      final popupWidth = (chromeWidth + textWidth)
          .clamp(chromeWidth, popupMaxWidth)
          .toDouble();
      final direction = Directionality.of(context);
      final preferredLeft = direction == TextDirection.rtl
          ? caretTop.dx - popupWidth + 14
          : caretTop.dx - 14;
      final left = preferredLeft
          .clamp(
            sides.left + _checklistPopupScreenInset,
            stackRenderObject.size.width -
                sides.right -
                popupWidth -
                _checklistPopupScreenInset,
          )
          .toDouble();
      final safeTop = media.padding.top + _checklistPopupScreenInset;
      final top =
          (caretTop.dy - _checklistPopupHeight - _checklistPopupCaretGap)
              .clamp(
                safeTop,
                stackRenderObject.size.height -
                    media.padding.bottom -
                    _checklistPopupHeight -
                    _checklistPopupScreenInset,
              )
              .toDouble();
      return _ChecklistPopupGeometry(left: left, top: top, width: popupWidth);
    } catch (error) {
      if (kDebugMode) {
        debugPrint(
          '[ChecklistPrompt] caret geometry unavailable: '
          '${error.runtimeType}',
        );
      }
      return null;
    }
  }

  Widget _buildChecklistPopup() {
    final geometry = _checklistPopupGeometry;
    if (geometry == null || !_checklistPromptController.state.isVisible) {
      return const SizedBox.shrink();
    }

    final colorScheme = Theme.of(context).colorScheme;
    final popup = TextButton.icon(
      key: const ValueKey('open_focused_checklist'),
      focusNode: _checklistPopupFocusNode,
      onPressed: _openFocusedChecklistEditor,
      onHover: _setChecklistPopupHovered,
      style: TextButton.styleFrom(
        foregroundColor: colorScheme.onSurface,
        backgroundColor: colorScheme.surfaceContainerHigh,
        shadowColor: Colors.black.withValues(alpha: 0.12),
        elevation: 2,
        minimumSize: Size.zero,
        padding: const EdgeInsets.symmetric(
          horizontal: _checklistPopupHorizontalPadding,
        ),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.standard,
        shape: const StadiumBorder(),
        textStyle: _checklistPopupTextStyle,
      ),
      icon: const Icon(Icons.view_list_rounded, size: _checklistPopupIconSize),
      label: Text(
        context.l10n.openChecklistView,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
    return Positioned(
      left: geometry.left,
      top: geometry.top,
      width: geometry.width,
      height: _checklistPopupHeight,
      child: TextFieldTapRegion(
        child: Listener(
          key: const ValueKey('open_focused_checklist_popup'),
          behavior: HitTestBehavior.opaque,
          onPointerDown: (_) => _setChecklistPopupPressed(true),
          onPointerUp: (_) => _setChecklistPopupPressed(false),
          onPointerCancel: (_) => _setChecklistPopupPressed(false),
          child: SizedBox.expand(child: popup),
        ),
      ),
    );
  }

  void _handleChecklistEditorTap() {
    // Quill resolves the tapped line after pointer down. Evaluate on the next
    // frame so a tap can never open the block at the previous caret position.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final block = _checklistBlockAtCaret;
      _checklistPromptController.onEditorTap(
        block: block,
        hasFocus: _focusNode.hasFocus,
        hasCollapsedSelection: _hasCollapsedChecklistSelection,
      );
      if (block?.isEligible ?? false) {
        _restartChecklistPopupAutoHide();
        _checklistPromptController.requestLayout();
        _syncChecklistPopupLayout();
      } else if (block?.isChecklistLine ?? false) {
        _showFocusedChecklistEligibilityGuidance(block?.failureReason);
      }
    });
  }

  void _showFocusedChecklistEligibilityGuidance(
    ChecklistDeltaFailureReason? reason,
  ) {
    final message = switch (reason) {
      ChecklistDeltaFailureReason.nonChecklistLine ||
      ChecklistDeltaFailureReason.empty ||
      ChecklistDeltaFailureReason.noItems ||
      ChecklistDeltaFailureReason.unterminatedLine =>
        context.l10n.focusedChecklistInvalidContent,
      ChecklistDeltaFailureReason.embed ||
      ChecklistDeltaFailureReason.textBlockAttributes ||
      ChecklistDeltaFailureReason.incompatibleBlock =>
        context.l10n.focusedChecklistUnsupportedContent,
      _ => context.l10n.focusedChecklistInvalidContent,
    };
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  }

  /// Shows the edits of a checklist open beside this note, which become part of
  /// [_controller], and of its undo history, when the checklist closes.
  void _showPreview(List<Map<String, dynamic>> bodyDelta) {
    if (!mounted || !_isReference) return;
    final document = documentFromJsonSafe(bodyDelta)
      ..setCustomRules(customQuillRules);
    final retired = _preview;
    setState(() {
      _preview = QuillController(
        document: document,
        selection: const TextSelection.collapsed(offset: 0),
        readOnly: true,
      );
    });
    _retirePreview(retired);
  }

  void _endPreview() {
    if (!mounted) return;
    final retired = _preview;
    setState(() => _preview = null);
    _retirePreview(retired);
  }

  void _retirePreview(QuillController? controller) {
    if (controller == null) return;
    // It is still in the tree until the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _hasPageBeside = NotePaneHost.hasPageBeside(context);
    _isReference = NotePaneHost.isReference(context);
    _previewWanted.value = _isReference;
  }

  /// Closes the page that makes this note read-only, then edits the note where
  /// [tap] was, or else where it was last edited.
  void _editAgain([Offset? tap]) {
    if (_cannotEdit) return;
    final body = _editorKey.currentState?.renderEditor;
    final hasBody = body != null && body.attached && body.hasSize;
    _resumeAt = (
      inTitle:
          tap != null && hasBody && tap.dy < body.localToGlobal(Offset.zero).dy,
      offset: tap != null && hasBody
          ? body.getPositionForOffset(tap).offset
          : null,
    );
    unawaited(NotePaneHost.closePageBeside(context));
  }

  void _resumeEditing() {
    final resumeAt = _resumeAt;
    _resumeAt = null;
    if (resumeAt == null || !mounted) return;
    if (resumeAt.inTitle) {
      _titleFocusNode.requestFocus();
      return;
    }
    final offset = resumeAt.offset;
    if (offset != null) {
      _controller.updateSelection(
        TextSelection.collapsed(
          offset: offset.clamp(0, _controller.document.length - 1),
        ),
        ChangeSource.local,
      );
    }
    _focusNode.requestFocus();
  }

  Future<void> _waitForChecklistRouteFrame() async {
    await WidgetsBinding.instance.endOfFrame;
  }

  Future<dynamic> _openChecklist(
    Widget Function(ValueChanged<List<Map<String, dynamic>>> onPreview) page,
  ) async {
    var isOpen = true;
    final result = await openBesideNote(
      context,
      // A preview on its way when the checklist closes must not arrive.
      page((bodyDelta) {
        if (isOpen) _showPreview(bodyDelta);
      }),
    );
    isOpen = false;
    _endPreview();
    return result;
  }

  Future<void> _openFocusedChecklistEditor() async {
    if (_hasPageBeside || _cannotEditAfterRecovery) return;
    _changeTimer?.cancel();
    _cancelChecklistPopupAutoHide();
    _isChecklistPopupPressed = false;
    final previousSelection = _controller.selection;
    final selectedBlock = _checklistBlockAtCaret?.slice;
    if (selectedBlock == null) {
      _refreshChecklistEligibility();
      return;
    }
    _focusNode.unfocus();
    if (!_cannotEdit && !await _enqueueSave()) return;
    if (!mounted) return;

    final session = _checklistDeltaCodec.createEditSession(
      title: _titleController.text,
      document: _controller.document,
      caretOffset: previousSelection.baseOffset,
      selectionStart: previousSelection.start,
      selectionEnd: previousSelection.end,
    );
    if (session == null) {
      snackbar(context.l10n.somethingWentWrongTryAgain, Colors.orange);
      _refreshChecklistEligibility();
      return;
    }
    await _waitForChecklistRouteFrame();
    if (!mounted) return;

    final result = await _openChecklist(
      (onPreview) => RichChecklistEditor(
        note: _note,
        session: session,
        onPreview: onPreview,
        previewWanted: _previewWanted,
      ),
    );
    if (!mounted || result is! RichChecklistEditorResult) return;
    await _applyChecklistEditorResult(result, previousSelection);
    _resumeEditing();
  }

  Future<void> _openChecklistCollectionEditor() async {
    if (_hasPageBeside || _cannotEditAfterRecovery) return;
    _changeTimer?.cancel();
    _cancelChecklistPopupAutoHide();
    _isChecklistPopupPressed = false;
    final previousSelection = _controller.selection;
    _focusNode.unfocus();
    if (!_cannotEdit && !await _enqueueSave()) return;
    if (!mounted) return;

    final session = _checklistDeltaCodec.createCollectionEditSession(
      title: _titleController.text,
      document: _controller.document,
      selectionStart: previousSelection.start,
      selectionEnd: previousSelection.end,
    );
    if (session == null) return;
    await _waitForChecklistRouteFrame();
    if (!mounted) return;

    final result = await _openChecklist(
      (onPreview) => RichChecklistCollectionEditor(
        note: _note,
        session: session,
        onPreview: onPreview,
        previewWanted: _previewWanted,
      ),
    );
    if (!mounted || result is! RichChecklistCollectionEditorResult) return;
    await _applyChecklistCollectionEditorResult(result, previousSelection);
    _resumeEditing();
  }

  Future<void> _applyChecklistEditorResult(
    RichChecklistEditorResult result,
    TextSelection previousSelection,
  ) async {
    final previousChangesSubscription = _changesSubscription;
    _changesSubscription = null;
    unawaited(previousChangesSubscription?.cancel());
    if (!mounted) return;
    final currentBody = _controller.document.toDelta();
    final currentSlice = currentBody
        .slice(
          result.replacementStart,
          result.replacementStart + result.replacementLength,
        )
        .toJson();
    final maxSelectionOffset =
        documentFromJsonSafe(result.bodyDelta).length - 1;
    final restoredSelection = TextSelection(
      baseOffset: result.selectionStart.clamp(0, maxSelectionOffset),
      extentOffset: result.selectionEnd.clamp(0, maxSelectionOffset),
      affinity: previousSelection.affinity,
      isDirectional: previousSelection.isDirectional,
    );
    if (!result.requiresFullRefresh &&
        _checklistDeltaCodec.fingerprintOperations(currentSlice) ==
            result.sourceFingerprint) {
      final transaction = Delta()..retain(result.replacementStart);
      for (final operation in Delta.fromJson(
        result.replacementDelta,
      ).toList()) {
        transaction.push(operation);
      }
      transaction.delete(result.replacementLength);
      _controller.compose(transaction, restoredSelection, ChangeSource.local);
      _controller.updateSelection(restoredSelection, ChangeSource.local);
    } else {
      final document = documentFromJsonSafe(result.bodyDelta);
      document.setCustomRules(customQuillRules);
      _controller.document = document;
      _controller.updateSelection(restoredSelection, ChangeSource.local);
    }
    _changesSubscription = _controller.changes.listen(
      _controllerChangesListener,
    );
    _invalidateFindForDocumentChange();
    if (_titleController.text != result.title) {
      _titleController.text = result.title;
    }
    if (result.unsaved) {
      _scheduleAutosave();
    } else {
      _note
        ..title = result.title
        ..content = result.content
        ..plainText = result.plainText;
      _savedEditorContent = _editorSnapshot(
        result.title,
        documentFromJsonSafe(result.bodyDelta),
      ).content;
      _baseStoredContent = result.content;
      _baseStoredTitle = result.title;
    }
    _checkboxService.invalidateCache();
    _updateChecklistProgress();
    _checklistPromptController.updateBlock(null);
    if (mounted) setState(() {});
  }

  Future<void> _applyChecklistCollectionEditorResult(
    RichChecklistCollectionEditorResult result,
    TextSelection previousSelection,
  ) async {
    final previousChangesSubscription = _changesSubscription;
    _changesSubscription = null;
    unawaited(previousChangesSubscription?.cancel());
    if (!mounted) return;
    final maxSelectionOffset =
        documentFromJsonSafe(result.bodyDelta).length - 1;
    final restoredSelection = TextSelection(
      baseOffset: result.selectionStart.clamp(0, maxSelectionOffset),
      extentOffset: result.selectionEnd.clamp(0, maxSelectionOffset),
      affinity: previousSelection.affinity,
      isDirectional: previousSelection.isDirectional,
    );
    var appliedTransaction = false;
    if (!result.requiresFullRefresh) {
      try {
        final transaction = _checklistDeltaCodec.buildCollectionTransaction(
          currentBodyDelta: _controller.document.toDelta().toJson(),
          replacements: result.replacements,
        );
        if (transaction.isNotEmpty) {
          _controller.compose(
            transaction,
            restoredSelection,
            ChangeSource.local,
          );
        }
        _controller.updateSelection(restoredSelection, ChangeSource.local);
        appliedTransaction = true;
      } on ChecklistBlockStaleException {
        appliedTransaction = false;
      }
    }
    if (!appliedTransaction) {
      final document = documentFromJsonSafe(result.bodyDelta);
      document.setCustomRules(customQuillRules);
      _controller.document = document;
      _controller.updateSelection(restoredSelection, ChangeSource.local);
    }
    _changesSubscription = _controller.changes.listen(
      _controllerChangesListener,
    );
    _invalidateFindForDocumentChange();
    if (_titleController.text != result.title) {
      _titleController.text = result.title;
    }
    if (result.unsaved) {
      _scheduleAutosave();
    } else {
      _note
        ..title = result.title
        ..content = result.content
        ..plainText = result.plainText;
      _savedEditorContent = _editorSnapshot(
        result.title,
        documentFromJsonSafe(result.bodyDelta),
      ).content;
      _baseStoredContent = result.content;
      _baseStoredTitle = result.title;
    }
    _checkboxService.invalidateCache();
    _updateChecklistProgress();
    _checklistPromptController.updateBlock(null);
    if (mounted) setState(() {});
  }

  NoteFindSnapshot _captureFindSnapshot() {
    return (
      document: NoteSearchDocument.fromDeltaJson(
        _controller.document.toDelta().toJson().cast<Map<String, dynamic>>(),
      ),
      revision: _noteSearchRevision,
    );
  }

  void _invalidateFindForDocumentChange() {
    _noteSearchRevision += 1;
    _findController.refreshForDocumentChange();
  }

  void _onFindChanged() {
    if (mounted) setState(() {});
  }

  void _openFind({bool showReplace = false}) {
    if (_findController.isOpen) {
      if (showReplace && !_cannotEdit) {
        _findController.showReplace();
      } else {
        _findController.focusQuery();
      }
      return;
    }

    final selection = _controller.selection;
    var anchor = 0;
    var seed = '';
    if (selection.isValid) {
      anchor = selection.start.clamp(0, _controller.document.length - 1);
      final selectionLength = selection.end - selection.start;
      if (!selection.isCollapsed && selectionLength <= 200) {
        final selected = _controller.document.getPlainText(
          selection.start,
          selectionLength,
        );
        if (!selected.contains('\n') && !selected.contains('\uFFFC')) {
          seed = selected;
        }
      }
    }
    _cancelChecklistPopupAutoHide();
    _checklistPromptController.updateBlock(null);
    _findController.open(anchorOffset: anchor, seed: seed);
    if (showReplace && !_cannotEdit) {
      _findController.showReplace();
    }
  }

  void _closeFind(bool fromKeyboard) {
    if (!_findController.isOpen) return;
    final platform = Theme.of(context).platform;
    final mobile =
        platform == TargetPlatform.android || platform == TargetPlatform.iOS;
    _findController.close();
    if (fromKeyboard || !mobile) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _focusNode.canRequestFocus) _focusNode.requestFocus();
      });
    } else {
      FocusManager.instance.primaryFocus?.unfocus();
    }
  }

  void _activateFindMatch(NoteSearchMatch match) {
    if (!mounted || !_findController.isOpen) return;
    _controller.updateSelection(
      TextSelection(baseOffset: match.start, extentOffset: match.end),
      ChangeSource.local,
    );
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted && _findController.isOpen) {
        _scrollFindMatchIntoView(match);
      }
    });
  }

  void _scrollFindMatchIntoView(NoteSearchMatch match) {
    if (!_quillScrollController.hasClients) return;
    final editorState = _editorKey.currentState;
    final viewportContext =
        _quillScrollController.position.context.notificationContext;
    final viewportBox = viewportContext?.findRenderObject();
    if (editorState == null || viewportBox is! RenderBox) return;

    try {
      final renderEditor = editorState.renderEditor;
      final startRect = renderEditor.getLocalRectForCaret(
        TextPosition(offset: match.start),
      );
      final endRect = renderEditor.getLocalRectForCaret(
        TextPosition(
          offset: match.end.clamp(0, _controller.document.length - 1),
        ),
      );
      final matchTop = renderEditor.localToGlobal(startRect.topLeft).dy;
      final matchBottom = renderEditor.localToGlobal(endRect.bottomLeft).dy;
      final viewportTop = viewportBox.localToGlobal(Offset.zero).dy;
      final viewportBottom = viewportTop + viewportBox.size.height;
      const margin = 20.0;
      var delta = 0.0;
      if (matchTop < viewportTop + margin) {
        delta = matchTop - viewportTop - margin;
      } else if (matchBottom > viewportBottom - margin) {
        delta = matchBottom - viewportBottom + margin;
      }
      if (delta == 0) return;
      final position = _quillScrollController.position;
      final target = (position.pixels + delta).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      _quillScrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
      );
    } catch (_) {
      // The editor can relayout while a keyboard or replacement row animates.
    }
  }

  Future<void> _replaceFindMatch({required bool replaceAll}) async {
    if (_cannotEdit || !_findController.canReplace) return;
    final request = await _findController.buildReplacementRequest(
      replaceAll: replaceAll,
    );
    if (!mounted || !request.plan.isValid || request.plan.edits.isEmpty) {
      return;
    }
    if (request.revision != _noteSearchRevision) {
      _findController.refreshForDocumentChange();
      return;
    }

    final transaction = NoteSearchDeltaComposer.build(
      _controller.document,
      request.plan,
    );
    if (transaction.isEmpty) return;
    final firstEdit = request.plan.edits.first;
    final selectionOffset = firstEdit.start + firstEdit.replacement.length;
    final selection = TextSelection.collapsed(offset: selectionOffset);
    _noteSearchRevision += 1;
    _controller.compose(transaction, selection, ChangeSource.local);
    _controller.updateSelection(selection, ChangeSource.local);
    _findController.anchorAfterReplacement(selectionOffset);

    if (replaceAll) {
      final messenger = ScaffoldMessenger.of(context);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            context.l10n.replacedOccurrences(request.plan.edits.length),
          ),
          action: SnackBarAction(
            label: context.l10n.undo,
            onPressed: () {
              _controller.undo();
              _findController.refreshForDocumentChange(
                anchorOffset: firstEdit.start,
              );
            },
          ),
        ),
      );
    }
  }

  /// Scrolls the editor to ensure the caret is visible above the toolbar
  void _scrollToCaret() {
    if (!mounted || !_hasEditorCaretFocus) return;

    final cellFocus = _embedEditing.focusNode;
    final editorState = cellFocus == null
        ? _editorKey.currentState
        : cellFocus.context?.findAncestorStateOfType<EditorState>();
    if (editorState == null) return;

    final selection = (_embedEditing.controller ?? _controller).selection;
    if (!selection.isValid || !selection.isCollapsed) return;

    try {
      final renderEditor = editorState.renderEditor;
      final caretRect = renderEditor.getLocalRectForCaret(
        TextPosition(offset: selection.baseOffset),
      );

      // Convert caret position to global coordinates
      final caretGlobal = renderEditor.localToGlobal(caretRect.bottomLeft);

      // Get screen height and keyboard insets directly
      final views = WidgetsBinding.instance.platformDispatcher.views;
      if (views.isEmpty) return;
      final view = views.first;
      final screenHeight = view.physicalSize.height / view.devicePixelRatio;
      final keyboardHeight = view.viewInsets.bottom / view.devicePixelRatio;

      // Get the scroll view's position on screen
      if (!_quillScrollController.hasClients) return;
      final scrollPosition = _quillScrollController.position;

      // Toolbar height estimate (toolbar + safe area + link preview + margin)
      const toolbarHeight = 96.0;

      // Calculate where the visible bottom edge is (above keyboard and toolbar)
      final visibleBottom = screenHeight - keyboardHeight - toolbarHeight;

      // Only scroll if caret is below visible area
      if (caretGlobal.dy > visibleBottom) {
        final scrollAmount = caretGlobal.dy - visibleBottom;
        final targetScroll = scrollPosition.pixels + scrollAmount;
        _quillScrollController.animateTo(
          targetScroll.clamp(0.0, scrollPosition.maxScrollExtent),
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
        );
      }
    } catch (e) {
      // Silently handle if render editor not ready
    }
  }

  /// Scrolls to caret with keyboard-aware timing
  void _scrollToCaretAfterKeyboard() {
    if (!mounted || !_hasEditorCaretFocus) return;

    // Cancel any pending scroll timers to prevent conflicts
    for (final timer in _scrollTimers) {
      timer.cancel();
    }
    _scrollTimers.clear();

    // First scroll immediately after layout settles
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_hasEditorCaretFocus) return;
      _scrollToCaret();
    });

    // Second scroll during keyboard animation (~250ms)
    _scrollTimers.add(
      Timer(const Duration(milliseconds: 250), () {
        if (!mounted || !_hasEditorCaretFocus) return;
        SchedulerBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_hasEditorCaretFocus) return;
          _scrollToCaret();
        });
      }),
    );

    // Third scroll after keyboard animation fully completes (~500ms)
    // Some devices have slower keyboard animations
    _scrollTimers.add(
      Timer(const Duration(milliseconds: 500), () {
        if (!mounted || !_hasEditorCaretFocus) return;
        SchedulerBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_hasEditorCaretFocus) return;
          _scrollToCaret();
        });
      }),
    );
  }

  StreamSubscription<AttachmentRepairNotification>?
  _attachmentRepairSubscription;
  AttachmentRepairScope? _attachmentRepairScope;

  void _onAttachmentRepaired(AttachmentRepairNotification event) {
    if (!mounted ||
        event.noteId != _note.id ||
        !event.scope.isCurrent ||
        !identical(event.scope, _attachmentRepairScope)) {
      return;
    }
    if (event.scope.reconcile(event.noteId, _note.attachments)) setState(() {});
  }

  void _onNoteChanged(NoteEvent event) {
    if (!mounted || event.note.id != _note.id) return;
    if (!identical(event.note, _note)) {
      // Background notification actions update SQLite in a separate Flutter
      // engine. Merge only reminder-owned metadata so an editor that is open
      // in the main isolate keeps any unsaved title or content changes.
      _note.completed = event.note.completed;
      _note.reminder = event.note.reminder;
      _note.updatedAt = event.note.updatedAt;
      if (event.origin == ModelChangeOrigin.remoteSync &&
          event.event != 'deleted') {
        _queueStoredMerge(adoptMetadata: true);
      }
    }
    setState(() {});
  }

  void _queueStoredMerge({bool adoptMetadata = false}) {
    if (_isClosing || _note.id == null) return;
    _storedMergeAdoptsMetadata |= adoptMetadata;
    if (_storedMergeQueued) return;
    _storedMergeQueued = true;
    _saveTail = _saveTail.then((_) async {
      _storedMergeQueued = false;
      final adopt = _storedMergeAdoptsMetadata;
      _storedMergeAdoptsMetadata = false;
      try {
        await _mergeStoredRevision(adoptMetadata: adopt);
      } catch (error, stackTrace) {
        AppLogger.error(
          'Failed to merge a newer note revision',
          error,
          stackTrace,
        );
      }
    });
  }

  Future<bool> _mergeStoredRevision({bool adoptMetadata = false}) async {
    if (!mounted || _note.id == null || _savedAsCopy) return false;
    if (adoptMetadata) {
      await _note.adoptStoredMetadata();
      if (!mounted) return false;
      _controller.readOnly = _cannotEdit;
      if (_backgroundColor != _note.color) {
        setState(() => _backgroundColor = _note.color);
      }
    }
    final stored = await _note.readStoredEditorState();
    if (stored == null || !mounted) return false;
    if (stored.content == _baseStoredContent) return true;
    final remote = NoteEditorContent.parse(
      stored.content,
      fallbackTitle: stored.title,
    );
    final local = NoteEditorContent(
      _titleController.text,
      _controller.document.toDelta().toJson(),
    );
    final base = NoteEditorContent.parse(
      _baseStoredContent,
      fallbackTitle: _baseStoredTitle,
    );
    final merged = mergeNoteEditorContent(
      base: base,
      local: local,
      remote: remote,
    );
    final remoteSnapshot = _NoteEditorSaveSnapshot(
      remote.title,
      remote.encode(),
    );
    _applyMergedContent(merged);
    _baseStoredContent = stored.content;
    _baseStoredTitle = stored.title;
    _savedEditorContent = remoteSnapshot.content;
    _note
      ..title = stored.title
      ..content = stored.content
      ..plainText = remoteSnapshot.plainText;
    if (merged.encode() != remoteSnapshot.content) _scheduleAutosave();
    return true;
  }

  Future<_NoteEditorSaveSnapshot?> _mergeSnapshotWithoutEditor(
    _NoteEditorSaveSnapshot snapshot,
  ) async {
    await _note.adoptStoredMetadata();
    final stored = await _note.readStoredEditorState();
    if (stored == null) return null;
    final remote = NoteEditorContent.parse(
      stored.content,
      fallbackTitle: stored.title,
    );
    final last = _lastStored;
    final own = last != null && snapshot.capture <= last.captures
        ? last.snapshot
        : null;
    // An open editor may have stored newer text than this save holds.
    final local = own != null && own.capture > snapshot.capture
        ? own
        : snapshot;
    final merged = mergeNoteEditorContent(
      base: own != null
          ? NoteEditorContent.parse(own.content)
          : NoteEditorContent.parse(
              snapshot.baseContent,
              fallbackTitle: snapshot.baseTitle,
            ),
      local: NoteEditorContent.parse(local.content),
      remote: remote,
    );
    final remoteSnapshot = _NoteEditorSaveSnapshot(
      remote.title,
      remote.encode(),
    );
    _baseStoredContent = stored.content;
    _baseStoredTitle = stored.title;
    _savedEditorContent = remoteSnapshot.content;
    _note
      ..title = stored.title
      ..content = stored.content
      ..plainText = remoteSnapshot.plainText;
    return _NoteEditorSaveSnapshot(
      merged.title,
      merged.encode(),
      baseContent: stored.content,
      baseTitle: stored.title,
      capture: ++_captures,
    );
  }

  static Delta _withoutFinalNewline(Delta document) {
    final ops = document.toList();
    final last = ops.removeLast();
    final text = last.data as String;
    final trimmed = Delta();
    for (final op in ops) {
      trimmed.push(op);
    }
    if (text.length > 1) {
      trimmed.insert(text.substring(0, text.length - 1), last.attributes);
    }
    return trimmed;
  }

  static Delta _documentChange(Delta current, Delta target) {
    final change = _withoutFinalNewline(current)
        .diff(_withoutFinalNewline(target));
    final attributes = Delta.diffAttributes(
      current.last.attributes,
      target.last.attributes,
    );
    if (attributes == null || attributes.isEmpty) return change;
    return change.compose(
      Delta()
        ..retain(_textLength(target) - 1)
        ..retain(1, attributes),
    );
  }

  void _applyMergedContent(NoteEditorContent merged) {
    final target = Delta.fromJson(merged.body);
    final change = _documentChange(_controller.document.toDelta(), target);
    if (change.isNotEmpty) {
      final selection = _controller.selection;
      final limit = _textLength(target) - 1;
      int moved(int offset) =>
          change.transformPosition(offset).clamp(0, limit < 0 ? 0 : limit);
      final nextSelection = selection.copyWith(
        baseOffset: moved(selection.baseOffset),
        extentOffset: moved(selection.extentOffset),
      );
      final history = _controller.document.history;
      final previousIgnoreFocus = _controller.ignoreFocusOnTextChange;
      _controller.ignoreFocusOnTextChange = true;
      try {
        history.ignoreChange = true;
        try {
          _controller.compose(change, nextSelection, ChangeSource.remote);
        } finally {
          history.ignoreChange = false;
        }
        history.transform(change);
      } catch (error, stackTrace) {
        AppLogger.error('Replacing the editor document', error, stackTrace);
        final previousChanges = _changesSubscription;
        _changesSubscription = null;
        unawaited(previousChanges?.cancel());
        final document = Document.fromDelta(target)
          ..setCustomRules(customQuillRules);
        document.history.stack = history.stack;
        document.history.transform(change);
        _controller.document = document;
        _controller.updateSelection(nextSelection, ChangeSource.remote);
        _changesSubscription = _controller.changes.listen(
          _controllerChangesListener,
        );
      } finally {
        _controller.ignoreFocusOnTextChange = previousIgnoreFocus;
      }
      final shown = _controller.document.toDelta();
      if (!_sameDelta(shown, target)) {
        throw StateError('The merged note could not be shown in the editor');
      }
      _invalidateFindForDocumentChange();
      _checkboxService.invalidateCache();
      _updateChecklistProgress();
    }
    if (_titleController.text != merged.title) {
      final cursor = _titleController.selection.baseOffset;
      _titleController.value = TextEditingValue(
        text: merged.title,
        selection: TextSelection.collapsed(
          offset: cursor < 0
              ? merged.title.length
              : cursor.clamp(0, merged.title.length),
        ),
      );
    }
    if (mounted) setState(() {});
  }

  static bool _sameDelta(Delta a, Delta b) => a.diff(b).isEmpty;

  static int _textLength(Delta document) =>
      document.toList().fold(0, (length, op) => length + (op.length ?? 0));

  Future<void> _showOverdueReminderDialogIfNeeded() async {
    if (!mounted || !_note.hasReminderExpired) return;
    await DueReminderPresenter.instance.showIfDue(
      note: _note,
      shownOccurrences: _shownDueReminderOccurrences,
      context: context,
      onMarkDone: () async {
        if (!await _enqueueSave()) return false;
        final rowId = await _note.done();
        if (mounted) setState(() {});
        return rowId >= 0;
      },
    );
  }

  void _scrollToAttachments() {
    // Scroll carousel to end to show the newly added attachment
    // Use a delay to ensure the UI has rebuilt with the new attachment
    Future.delayed(const Duration(milliseconds: 300), () {
      if (mounted && _carouselScrollController.hasClients) {
        _carouselScrollController.animateTo(
          _carouselScrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }

  void _appendTranscriptToNote(String text, NoteRecording recording) {
    if (text.isEmpty) return;

    final document = _controller.document;
    final length = document.length;

    // Find the index of this recording in attachments
    final recordingIndex = _note.recordings.indexWhere(
      (r) => r.src == recording.src,
    );

    // Create audio tag text with # prefix
    final audioTitle = recording.title ?? 'Audio Recording';
    final audioTag = '#$audioTitle';

    // Insert: newline + audio tag + newline + transcript text + newline (for spacing)
    // Both tag and transcript will be inside the blockquote
    final insertText = '\n$audioTag\n$text\n';
    document.insert(length - 1, insertText);

    // Calculate positions for formatting
    final audioTagStart = length; // After the first newline
    final audioTagLength = audioTag.length;
    final transcriptStart =
        audioTagStart + audioTagLength + 1; // After audio tag and newline
    final transcriptLength = text.length;

    // Format audio tag as a link with audio://index scheme
    // Using index makes it easy to recreate on synced devices
    _controller.formatText(
      audioTagStart,
      audioTagLength,
      LinkAttribute('audio://$recordingIndex'),
    );

    // Make audio tag bold
    _controller.formatText(audioTagStart, audioTagLength, Attribute.bold);

    // Apply blockquote to both audio tag and transcript text
    _controller.formatText(audioTagStart, audioTagLength, Attribute.blockQuote);
    _controller.formatText(
      transcriptStart,
      transcriptLength,
      Attribute.blockQuote,
    );

    // Move cursor to the end
    _controller.updateSelection(
      TextSelection.collapsed(offset: length - 1 + insertText.length),
      ChangeSource.local,
    );
  }

  /// Custom link action picker that disables long-press menu for audio:// links
  Future<LinkMenuAction> _audioLinkActionPicker(
    BuildContext context,
    String link,
    Node node,
  ) async {
    // For audio links, don't show any menu - just return none
    if (link.startsWith('audio://')) {
      return LinkMenuAction.none;
    }
    // For other links, use default behavior
    return defaultLinkActionPickerDelegate(context, link, node);
  }

  Future<bool> _changeRecordings(Future<void> Function() change) async {
    try {
      await change();
    } catch (error, stackTrace) {
      AppLogger.error('Failed to change a recording', error, stackTrace);
      if (mounted) snackbar(context.l10n.errorSavingNote, Colors.red);
      return false;
    }
    if (mounted) setState(() {});
    return true;
  }

  Future<void> _deleteRecording(int index, String src) async {
    if (!await _changeRecordings(() => _note.removeRecording(src))) return;
    _audioPlayerKeys.remove(src);
    if (mounted) _removeAudioTagsForIndex(index);
  }

  /// Remove audio link tags from document when a recording is deleted
  void _removeAudioTagsForIndex(int index) {
    final document = _controller.document;
    final delta = document.toDelta();

    // Find and remove links with audio://index format
    final targetLink = 'audio://$index';
    int offset = 0;

    for (final op in delta.toList()) {
      if (op.isInsert) {
        final data = op.data;
        if (data is String) {
          final attributes = op.attributes;
          if (attributes != null && attributes['link'] == targetLink) {
            // Remove the link attribute from this text
            _controller.formatText(
              offset,
              data.length,
              LinkAttribute(null), // Remove link
            );
          }
          offset += data.length;
        } else {
          offset += 1; // Embed
        }
      }
    }

    // Also update any links with higher indices (shift down by 1)
    _updateAudioLinkIndices(index);
  }

  /// Update audio link indices after a recording is removed
  void _updateAudioLinkIndices(int removedIndex) {
    final document = _controller.document;
    final delta = document.toDelta();

    int offset = 0;

    for (final op in delta.toList()) {
      if (op.isInsert) {
        final data = op.data;
        if (data is String) {
          final attributes = op.attributes;
          if (attributes != null) {
            final link = attributes['link'] as String?;
            if (link != null && link.startsWith('audio://')) {
              final indexStr = link.substring(8); // Remove 'audio://'
              final linkIndex = int.tryParse(indexStr);
              if (linkIndex != null && linkIndex > removedIndex) {
                // Update to new index (shifted down by 1)
                final newLink = 'audio://${linkIndex - 1}';
                _controller.formatText(
                  offset,
                  data.length,
                  LinkAttribute(newLink),
                );
              }
            }
          }
          offset += data.length;
        } else {
          offset += 1; // Embed
        }
      }
    }
  }

  /// Get recording by audio link index
  NoteRecording? _getRecordingByIndex(int index) {
    final recordings = _note.recordings;
    if (index >= 0 && index < recordings.length) {
      return recordings[index];
    }
    return null;
  }

  void _scrollToAndPlayAudio(String audioSrc) {
    final key = _audioPlayerKeys[audioSrc];
    if (key?.currentContext != null) {
      // Scroll to the audio player
      Scrollable.ensureVisible(
        key!.currentContext!,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      ).then((_) {
        // Start playing after scroll completes
        final state = key.currentState;
        if (state is NoteAudioPlayerState) {
          state.play();
        }
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _changeTimer?.cancel();
    _checklistEligibilityTimer?.cancel();
    _checklistLayoutRetryTimer?.cancel();
    _checklistPopupAutoHideTimer?.cancel();
    _changesSubscription?.cancel();
    // Cancel pending scroll timers
    for (final timer in _scrollTimers) {
      timer.cancel();
    }
    _scrollTimers.clear();
    // Clear checkbox tracking state
    _bubbleUpdatedOffsets.clear();
    _checkboxService.invalidateCache();
    _verticalSelectionAction?.dispose();
    _controller.removeListener(_didChangeSelection);
    _findController.removeListener(_onFindChanged);
    _findController.dispose();
    _embedEditing.removeListener(_onEmbedFocusChanged);
    _embedEditing.dispose();
    _controller.dispose();
    _titleController.dispose();
    _focusNode.removeListener(_focusListener);
    _titleFocusNode.removeListener(_titleFocusListener);
    _checklistPopupFocusNode.removeListener(_checklistPopupFocusListener);
    _checklistPromptController.removeListener(_onChecklistPromptChanged);
    HardwareKeyboard.instance.removeHandler(_handleChecklistPopupHardwareKey);
    HardwareKeyboard.instance.removeHandler(_handleFindHardwareKey);
    _checklistPromptController.dispose();
    _checklistProgress.dispose();
    _quillScrollController.removeListener(_requestChecklistPopupLayout);
    _focusNode.dispose();
    _titleFocusNode.dispose();
    _checklistPopupFocusNode.dispose();
    _note.unsub("changed", _onNoteChanged);
    _retirePreview(_preview);
    _previewWanted.dispose();
    _attachmentRepairSubscription?.cancel();
    _quillScrollController.dispose();
    _carouselScrollController.dispose();
    _toolbarScrollController.dispose();

    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _changeTimer?.cancel();
      unawaited(_enqueueSave());
    } else if (state == AppLifecycleState.resumed) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_showOverdueReminderDialogIfNeeded());
      });
    }
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    _requestChecklistPopupLayout();
    // Check keyboard visibility based on view insets
    // Guard against empty views on Windows during minimize/display changes
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (views.isEmpty) return;
    final bottomInset = views.first.viewInsets.bottom;
    final keyboardVisible = bottomInset > 0;
    if (_isKeyboardVisible != keyboardVisible) {
      final wasHidden = !_isKeyboardVisible;
      setState(() {
        _isKeyboardVisible = keyboardVisible;
      });

      // Keyboard just appeared while editor has focus - scroll to caret
      if (keyboardVisible && wasHidden && _hasEditorCaretFocus) {
        _scrollToCaretAfterKeyboard();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final largeScreen = isBigScreen(context);
    final wideAppBar =
        MediaQuery.sizeOf(context).width >= bigScreenWidthThreshold;
    final interceptDesktopLinkTaps =
        !_cannotEdit &&
        (switch (Theme.of(context).platform) {
          TargetPlatform.linux ||
          TargetPlatform.macOS ||
          TargetPlatform.windows => true,
          _ => false,
        });
    Color backgroundColor = _backgroundColor == Colors.transparent
        ? Theme.of(context).colorScheme.surface
        : _backgroundColor;

    late Color foregroundColor;
    late Color placeholderColor;

    if (isDark(backgroundColor)) {
      foregroundColor = Colors.white;
      placeholderColor = Colors.white30;
    } else {
      foregroundColor = Colors.black;
      placeholderColor = Colors.black38;
    }
    final editor = PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        unawaited(_closeEditor(result));
      },
      child: AbsorbPointer(
        absorbing: _isClosing,
        child: Stack(
          key: _editorStackKey,
          fit: StackFit.expand,
          children: [
            Scaffold(
              floatingActionButton:
                  _showAttachmentFab && !_cannotEdit && !_hasPageBeside
                  ? BubbleMenu(
                      fabIcon: Icons.attach_file,
                      fabSize: 56,
                      itemDistance: 100,
                      itemSize: 48,
                      items: [
                        BubbleMenuItem(
                          icon: Icons.image,
                          label: context.l10n.image,
                          onTap: _showImageSourceDialog,
                        ),
                        BubbleMenuItem(
                          icon: Icons.mic,
                          label: context.l10n.audio,
                          onTap: _handleAudioAttachment,
                        ),
                        BubbleMenuItem(
                          icon: Icons.draw,
                          label: context.l10n.sketch,
                          onTap: _handleSketchAttachment,
                        ),
                      ],
                    )
                  : null,
              appBar: PreferredSize(
                preferredSize: const Size.fromHeight(kToolbarHeight),
                child: ValueListenableBuilder<({int checked, int total})>(
                  valueListenable: _checklistProgress,
                  builder: (context, progress, _) => LayoutBuilder(
                    builder: (context, constraints) {
                      if (_isReference) {
                        return NoteEditorAppBar(
                          backgroundColor: backgroundColor,
                          foregroundColor: foregroundColor,
                          leading: const SizedBox.shrink(),
                          actions: [
                            if (!_cannotEdit)
                              IconButton(
                                key: const ValueKey('note_editor_edit_again'),
                                color: foregroundColor,
                                onPressed: _editAgain,
                                icon: const Icon(Icons.edit_outlined),
                                tooltip: context.l10n.editNote,
                              ),
                          ],
                        );
                      }
                      final inMenu = NoteEditorAppBarActions.actionsInMenu(
                        width:
                            constraints.maxWidth -
                            MediaQuery.paddingOf(context).horizontal,
                        leadingWidth: largeScreen
                            ? 96
                            : _hasPageBeside
                            ? 0
                            : kToolbarHeight,
                        titleWidth: NoteCheckboxProgressTitle.requiredWidth(
                          context,
                          checked: progress.checked,
                          total: progress.total,
                          withIcon: isIPhoneDuo,
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                        alwaysMoveColor: !wideAppBar,
                      );
                      return NoteEditorAppBar(
                        backgroundColor: backgroundColor,
                        foregroundColor: foregroundColor,
                        leadingWidth: largeScreen
                            ? 96
                            : _hasPageBeside
                            ? 0
                            : null,
                        // Leaving, and actions that could take the note away,
                        // wait until the page beside it has closed.
                        leading: _hasPageBeside
                            ? const SizedBox.shrink()
                            : Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  BackButton(
                                    color: foregroundColor,
                                    onPressed: () => unawaited(_closeEditor()),
                                  ),
                                  if (largeScreen)
                                    IconButton(
                                      color: foregroundColor,
                                      onPressed: () {
                                        setState(() {
                                          AppState.editorFullScreen =
                                              !AppState.editorFullScreen;
                                        });
                                      },
                                      icon: Icon(
                                        AppState.editorFullScreen
                                            ? Icons.fullscreen_exit
                                            : Icons.fullscreen,
                                      ),
                                    ),
                                ],
                              ),
                        title: NoteCheckboxProgressTitle(
                          checked: progress.checked,
                          total: progress.total,
                          backgroundColor: backgroundColor,
                          foregroundColor: foregroundColor,
                          onTap: progress.total == 0 || _hasPageBeside
                              ? null
                              : () =>
                                    unawaited(_openChecklistCollectionEditor()),
                        ),
                        actions: _note.trashed
                            ? [
                                IconButton(
                                  key: const ValueKey(
                                    'note_editor_search_action',
                                  ),
                                  color: foregroundColor,
                                  onPressed: _openFind,
                                  icon: const Icon(Icons.search),
                                  tooltip: context.l10n.findInNote,
                                ),
                                IconButton(
                                  color: foregroundColor,
                                  onPressed: () async {
                                    final navigator = Navigator.of(context);
                                    await _note.restoreFromTrash();
                                    if (mounted) {
                                      navigator.pop();
                                    }
                                  },
                                  icon: Icon(Icons.restore_from_trash),
                                  tooltip: context.l10n.restore,
                                ),
                              ]
                            : [
                                NoteEditorAppBarActions(
                                  note: _note,
                                  foregroundColor: foregroundColor,
                                  onSearch: _openFind,
                                  onColor: () => unawaited(_pickNoteColor()),
                                  onReminder: () => unawaited(_editReminder()),
                                  onPin: _togglePinned,
                                  onLabels: () => unawaited(_editLabels()),
                                  overflowMenu: _hasPageBeside
                                      ? const SizedBox.shrink()
                                      : _buildNoteOverflowMenu(inMenu),
                                  inMenu: inMenu,
                                ),
                              ],
                      );
                    },
                  ),
                ),
              ),
              backgroundColor: backgroundColor,
              body: DuoSafeArea(
                child: Column(
                  children: [
                    AnimatedSize(
                      duration: const Duration(milliseconds: 180),
                      curve: Curves.easeOutCubic,
                      child: IgnorePointer(
                        ignoring: _isReference,
                        child: NoteFindBar(
                          controller: _findController,
                          canEdit: !_cannotEdit,
                          backgroundColor: backgroundColor,
                          foregroundColor: foregroundColor,
                          onClose: _closeFind,
                          onReplace: () =>
                              unawaited(_replaceFindMatch(replaceAll: false)),
                          onReplaceAll: () =>
                              unawaited(_replaceFindMatch(replaceAll: true)),
                        ),
                      ),
                    ),
                    Expanded(
                      child: _NoteEditorScrollSurface(
                        key: const ValueKey('note_editor_scroll_surface'),
                        controller: _quillScrollController,
                        onTap: _cannotEdit
                            ? null
                            : (position) => _isReference
                                  ? _editAgain(position)
                                  : _focusEditorAtEnd(),
                        child: IgnorePointer(
                          // It can still be scrolled.
                          ignoring: _isReference,
                          child: Column(
                            children: [
                              IgnorePointer(
                                ignoring: _hasPageBeside,
                                child: NoteAttachmentsCarousel(
                                  note: _note,
                                  editable: !_cannotEditAfterRecovery,
                                  onPop: () => setState(() {}),
                                  scrollController: _carouselScrollController,
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.only(
                                  left: 16,
                                  right: 16,
                                ),
                                child: Focus(
                                  onKeyEvent: (node, event) {
                                    if (event is KeyDownEvent) {
                                      if (event.logicalKey ==
                                              LogicalKeyboardKey.enter ||
                                          event.logicalKey ==
                                              LogicalKeyboardKey.tab) {
                                        _handleTitleEnterPressed();
                                        return KeyEventResult.handled;
                                      }
                                    }
                                    return KeyEventResult.ignored;
                                  },
                                  child: TextField(
                                    controller: _titleController,
                                    focusNode: _titleFocusNode,
                                    autofocus:
                                        widget.autoFocus ||
                                        (!_cannotEdit && _note.content == ''),
                                    readOnly: _cannotEdit,
                                    maxLines: null,
                                    keyboardType: TextInputType.text,
                                    textInputAction: TextInputAction.next,
                                    onSubmitted: (_) =>
                                        _handleTitleEnterPressed(),
                                    onEditingComplete: _handleTitleEnterPressed,
                                    style: TextStyle(
                                      fontSize: 28,
                                      fontWeight: FontWeight.w600,
                                      color: foregroundColor,
                                    ),
                                    decoration: InputDecoration(
                                      isDense: true,
                                      contentPadding: EdgeInsets.only(
                                        bottom: 8,
                                      ),
                                      border: InputBorder.none,
                                      hintText: context.l10n.titleYourThought,
                                      hintStyle: TextStyle(
                                        fontSize: 28,
                                        fontWeight: FontWeight.w600,
                                        color: placeholderColor,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              _NoteEditorMetadata(
                                updatedAt: _note.updatedAt,
                                labels: _note.labels,
                                foregroundColor: foregroundColor,
                              ),
                              Theme(
                                data: Theme.of(context).copyWith(
                                  checkboxTheme: CheckboxThemeData(
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    side: BorderSide(
                                      width: 2,
                                      color: foregroundColor,
                                    ),
                                    splashRadius: 24,
                                    materialTapTargetSize:
                                        MaterialTapTargetSize.padded,
                                  ),
                                ),
                                child: DefaultTextStyle(
                                  style: TextStyle(color: foregroundColor),
                                  child: Focus(
                                    onKeyEvent: _handleKeyPressed,
                                    child: Listener(
                                      behavior: HitTestBehavior.translucent,
                                      onPointerDown: (_) =>
                                          _handleChecklistEditorTap(),
                                      child: QuillEditor.basic(
                                        scrollController:
                                            _quillScrollController,
                                        focusNode: _focusNode,
                                        controller: _preview ?? _controller,
                                        config: QuillEditorConfig(
                                          editorKey: _editorKey,
                                          onTapDown: (details, _) =>
                                              _embedEditing.handlesTapDown(
                                                _controller,
                                                details,
                                                _editorKey.currentState,
                                                _focusNode,
                                              ),
                                          onTapUp: (details, _) =>
                                              _embedEditing.handlesTapUp(
                                                _controller,
                                                details,
                                                _focusNode,
                                                _editorKey.currentState,
                                              ),
                                          onSingleLongTapStart: (details, _) =>
                                              _embedEditing.handlesGesture(
                                                _controller,
                                                details.globalPosition,
                                              ),
                                          onSingleLongTapMoveUpdate:
                                              (details, _) =>
                                                  _embedEditing.handlesGesture(
                                                    _controller,
                                                    details.globalPosition,
                                                  ),
                                          onSingleLongTapEnd: (details, _) =>
                                              _embedEditing.handlesGesture(
                                                _controller,
                                                details.globalPosition,
                                              ),
                                          checkBoxReadOnly:
                                              _note.trashed ||
                                              _cannotEditAfterRecovery,
                                          scrollable: false,
                                          padding: EdgeInsets.only(
                                            top: 0,
                                            bottom: 32,
                                            left: 16,
                                            right: 16,
                                          ),
                                          readOnlyMouseCursor:
                                              SystemMouseCursors.alias,
                                          showCursor:
                                              !_cannotEdit &&
                                              _embedEditing.controller == null,
                                          enableInteractiveSelection: true,
                                          enableSelectionToolbar:
                                              _embedEditing.controller == null,
                                          placeholder:
                                              context.l10n.startWriting,
                                          customLeadingBlockBuilder:
                                              customLeadingBlockBuilder,
                                          onKeyPressed: _handleEditorKey,
                                          customActions:
                                              _verticalSelectionAction == null
                                              ? null
                                              : <Type, Action<Intent>>{
                                                  ExtendSelectionVerticallyToAdjacentLineIntent:
                                                      _verticalSelectionAction!,
                                                },
                                          customRecognizerBuilder:
                                              interceptDesktopLinkTaps
                                              ? _buildDesktopLinkRecognizer
                                              : null,
                                          textSpanBuilder:
                                              (
                                                context,
                                                node,
                                                nodeOffset,
                                                text,
                                                style,
                                                recognizer,
                                              ) => NoteSearchHighlighter.build(
                                                node: node,
                                                nodeOffset: nodeOffset,
                                                text: text,
                                                style: style,
                                                recognizer: recognizer,
                                                matches: _findController
                                                    .renderedMatches,
                                                activeMatch: _findController
                                                    .currentMatch,
                                                matchColor:
                                                    isDark(backgroundColor)
                                                    ? Colors.amber.withValues(
                                                        alpha: 0.34,
                                                      )
                                                    : Colors.yellow.withValues(
                                                        alpha: 0.56,
                                                      ),
                                                activeMatchColor:
                                                    isDark(backgroundColor)
                                                    ? Colors.orangeAccent
                                                          .withValues(
                                                            alpha: 0.62,
                                                          )
                                                    : Colors.orange.withValues(
                                                        alpha: 0.58,
                                                      ),
                                              ),
                                          customStyles: buildQuillStyles(
                                            foregroundColor: foregroundColor,
                                            backgroundColor: backgroundColor,
                                            placeholderColor: placeholderColor,
                                            comfortableLists: true,
                                          ),
                                          embedBuilders: noteEmbedBuilders(
                                            note: _note,
                                            editing: _embedEditing,
                                          ),
                                          customLinkPrefixes: const [
                                            'audio://',
                                          ],
                                          linkActionPickerDelegate:
                                              _audioLinkActionPicker,
                                          onLaunchUrl: (url) {
                                            return;
                                          },
                                        ),
                                      ).withWebInputSemantics(),
                                    ),
                                  ),
                                ),
                              ),
                              ..._note.recordings.asMap().entries.map((entry) {
                                final index = entry.key;
                                final recording = entry.value;
                                _audioPlayerKeys[recording.src] ??= GlobalKey();
                                return NoteAudioPlayer(
                                  key: _audioPlayerKeys[recording.src],
                                  recording: recording,
                                  noteLocked: _note.locked,
                                  noteSessionUnlocked: _note.unlocked,
                                  passwordProtectedDecoder:
                                      _note.decryptAttachmentForSession,
                                  onDelete: _cannotEditAfterRecovery
                                      ? null
                                      : () => _deleteRecording(
                                          index,
                                          recording.src,
                                        ),
                                  onUpdate: _cannotEditAfterRecovery
                                      ? null
                                      : (updatedRecording) => _changeRecordings(
                                          () => _note.updateRecording(
                                            updatedRecording,
                                          ),
                                        ),
                                );
                              }),
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (!_cannotEdit && !_isReference)
                      _buildLinkPreview(backgroundColor, foregroundColor),
                    if (!_cannotEdit && !_isReference)
                      AnimatedSize(
                        duration: const Duration(milliseconds: 250),
                        curve: Curves.easeOutCubic,
                        child: _showAttachmentFab
                            ? const SizedBox.shrink()
                            : _buildToolbar(),
                      ),
                  ],
                ),
              ),
            ),
            if (!_hasPageBeside &&
                _checklistPromptController.state.isVisible &&
                _checklistPopupGeometry != null)
              _buildChecklistPopup(),
          ],
        ),
      ),
    );

    return editor;
  }

  /// Check if attachment limit is reached and show snackbar if so.
  bool _checkAttachmentLimit() {
    if (_note.attachments.length >= maxAttachmentsPerNote) {
      snackbar(
        context.l10n.maxAttachmentsReached(maxAttachmentsPerNote),
        Colors.orange,
      );
      return true;
    }
    return false;
  }

  void _showImageSourceDialog() async {
    if (_checkAttachmentLimit()) return;

    // On desktop, directly pick from gallery
    if (isDesktop) {
      _pickImage(ImageSource.gallery);
      return;
    }

    // On web, check if camera is available
    if (kIsWeb) {
      final hasCamera = await hasCameraAvailable();
      if (!hasCamera) {
        _pickImage(ImageSource.gallery);
        return;
      }
    }

    // Show bottom sheet with camera/gallery options
    if (!mounted) return;
    showModalBottomSheet(
      context: context,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.camera_alt),
                title: Text(context.l10n.camera),
                onTap: () {
                  Navigator.pop(context);
                  _pickImage(ImageSource.camera);
                },
              ),
              ListTile(
                leading: const Icon(Icons.image),
                title: Text(context.l10n.gallery),
                onTap: () {
                  Navigator.pop(context);
                  _pickImage(ImageSource.gallery);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickImage(ImageSource source) async {
    Uint8List? imageBytes;
    String ext = '.jpg';

    // On web with camera source, use the web camera capture
    if (kIsWeb && source == ImageSource.camera) {
      imageBytes = await captureImageFromWebCamera();
      if (imageBytes == null) return;
    } else {
      final picker = ImagePicker();
      final XFile? image = await picker.pickImage(source: source);
      if (image == null) return;
      imageBytes = await image.readAsBytes();
      ext = path.extension(image.path);
      if (ext.isEmpty) ext = '.jpg';
    }

    var processingVisible = false;
    void showProcessing() {
      if (!mounted || processingVisible) return;
      processingVisible = true;
      showAttachmentProcessingDialog(context, context.l10n.processingImage);
    }

    void dismissProcessing() {
      if (!mounted || !processingVisible) return;
      dismissAttachmentProcessingDialog(context);
      processingVisible = false;
    }

    showProcessing();

    PreparedImageAttachment? preparedImage;
    try {
      preparedImage =
          await (widget.imageAttachmentPreparationService ??
                  ImageAttachmentPreparationService.platform())
              .prepare(
                sourceBytes: imageBytes,
                extension: ext,
                generateBlurredThumbnail: true,
              );

      final noteImage = NoteImage(
        src: preparedImage.path,
        aspectRatio:
            '${preparedImage.dimensions.width}:${preparedImage.dimensions.height}',
        size: preparedImage.byteLength,
        lastModified: DateTime.now().toIso8601String(),
        index: _note.images.length,
        blurredThumbnail: preparedImage.blurredThumbnail,
      );

      if (!mounted) return;
      final added = await commitAttachmentWithRetry(
        context: context,
        sourcePath: preparedImage.path,
        commit: () => _note.addImage(noteImage),
        beforeFailurePrompt: () async => dismissProcessing(),
        beforeRetry: () async => showProcessing(),
        sourceLease: preparedImage.sourceLease,
      );
      if (added && mounted) _scrollToAttachments();
    } catch (error, stackTrace) {
      AppLogger.error(
        'Failed to prepare an image attachment',
        error,
        stackTrace,
      );
      if (mounted) {
        snackbar(context.l10n.attachmentCommitFailedTitle, Colors.red);
      }
    } finally {
      await preparedImage?.release();
      dismissProcessing();
    }
  }

  void _handleAudioAttachment() async {
    if (_checkAttachmentLimit()) return;

    final result = await showDialog<AudioRecordingResult>(
      context: context,
      builder: (context) => const AudioRecorderDialog(),
    );

    if (result != null && mounted) {
      final recording = NoteRecording(
        src: result.path,
        title: result.title,
        length: result.length,
        transcript: result.transcription,
      );
      final added = await commitAttachmentWithRetry(
        context: context,
        sourcePath: result.path,
        commit: () => _note.addRecording(recording),
      );
      if (!added || !mounted) return;
      _scrollToAttachments();
      // Append transcription to note if provided
      if (result.transcription != null && result.transcription!.isNotEmpty) {
        _appendTranscriptToNote(result.transcription!, recording);
      }
      // Set note title from first few words if note has no title
      if (_titleController.text.isEmpty &&
          result.transcription != null &&
          result.transcription!.isNotEmpty) {
        final words = result.transcription!
            .split(' ')
            .where((w) => w.isNotEmpty)
            .toList();
        if (words.isNotEmpty) {
          final titleWords = words.take(5).join(' ');
          _titleController.text = titleWords + (words.length > 5 ? '...' : '');
        }
      }
    }
  }

  void _handleSketchAttachment() async {
    if (_checkAttachmentLimit()) return;

    await openBesideNote(
      context,
      SketchPage(
        note: _note,
        sketch: SketchData(
          backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
        ),
      ),
      noteStaysEditable: true,
    );
    _scrollToAttachments();
  }

  Widget _buildToolbar() {
    final controller = _embedEditing.controller ?? _controller;
    final focusNode = _embedEditing.focusNode ?? _focusNode;
    return KeyedSubtree(
      key: ObjectKey(controller),
      child: NoteEditorToolbar(
        key: const Key('note_editor_toolbar'),
        controller: controller,
        focusNode: focusNode,
        showDocumentEmbeds: true,
        historyBinding: NoteEditorHistoryBinding.quill(_controller),
        readOnly: _cannotEdit,
        parentColor: _note.color,
        scrollController: _toolbarScrollController,
        note: _note,
        imageAttachmentPreparationService:
            widget.imageAttachmentPreparationService,
        onAppendTranscript: _appendTranscriptToNote,
        onAttachmentAdded: _scrollToAttachments,
        showKeyboardHide: _isKeyboardVisible,
        onHideKeyboard: focusNode.unfocus,
      ),
    );
  }

  void _scheduleAutosave() {
    if (_isClosing || _choosingLockPin) return;
    _changeTimer?.cancel();
    _changeTimer = Timer(const Duration(seconds: 1), () {
      unawaited(_enqueueSave());
    });
  }

  _NoteEditorSaveSnapshot _captureSaveSnapshot() => _editorSnapshot(
    _titleController.text,
    _controller.document,
  ).derivedFrom(_baseStoredContent, _baseStoredTitle, ++_captures);

  _NoteEditorSaveSnapshot _editorSnapshot(String title, Document document) {
    final contentDelta = document.toDelta().toJson();
    final combinedDeltaJson = <Map<String, dynamic>>[];

    if (title.isNotEmpty) {
      combinedDeltaJson.add({'insert': title});
      combinedDeltaJson.add({
        'insert': '\n',
        'attributes': {'header': 1},
      });
    }

    combinedDeltaJson.addAll(List<Map<String, dynamic>>.from(contentDelta));
    return _NoteEditorSaveSnapshot(title, json.encode(combinedDeltaJson));
  }

  Future<bool> _enqueueSave() {
    if (_choosingLockPin) return Future.value(false);
    late final _NoteEditorSaveSnapshot snapshot;
    try {
      snapshot = _captureSaveSnapshot();
    } catch (error, stackTrace) {
      AppLogger.error('Failed to capture note editor state', error, stackTrace);
      return Future<bool>.value(false);
    }

    final completer = Completer<bool>();
    _saveTail = _saveTail.then((_) async {
      try {
        completer.complete(await _persistSnapshot(snapshot));
      } catch (error, stackTrace) {
        AppLogger.error('Error saving note', error, stackTrace);
        completer.complete(false);
      }
    });
    return completer.future;
  }

  /// Edits stay out of the note until it is locked, so they are kept encrypted
  /// in case the app is killed while the PIN dialog is open.
  void _keepLockDraft() {
    if (!LockDraftStore.isSupported) return;
    _saveTail = _saveTail.then((_) async {
      if (!mounted || !_choosingLockPin || _note.locked || _savedAsCopy) return;
      try {
        final snapshot = _captureSaveSnapshot();
        final isNew = _note.id == null;
        if (snapshot.content == _savedEditorContent ||
            snapshot.content == _initialDraftContent ||
            (isNew && snapshot.isEmpty)) {
          return;
        }
        final id = isNew
            ? _note.syncId ??= const Uuid().v4()
            : const Uuid().v4();
        final kept = await LockDraftStore.put(
          AppState.db,
          LockDraft(
            id: id,
            title: snapshot.title,
            content: snapshot.content,
            noteId: _note.id,
            syncId: _note.syncId,
            baseTitle: snapshot.baseTitle,
            baseContent: snapshot.baseContent,
            labels: _note.labels,
            color: _note.color.toARGB32(),
            pinned: _note.pinned,
            archived: _note.archived,
            readOnly: _note.readOnly,
          ),
          replaces: _lockDraftId,
        );
        if (kept) _lockDraftId = id;
      } catch (error) {
        AppLogger.log('Unsaved edits not kept (${error.runtimeType})');
      }
    });
  }

  Future<void> _discardLockDraft() async {
    final id = _lockDraftId;
    if (id == null) return;
    try {
      await LockDraftStore.remove(AppState.db, id);
      _lockDraftId = null;
    } catch (error) {
      AppLogger.log('Saved draft not removed (${error.runtimeType})');
    }
  }

  Future<void> _enqueueLock(String password) {
    final pending = _pendingLockOperation;
    if (pending != null) return pending;

    _changeTimer?.cancel();
    late final _NoteEditorSaveSnapshot snapshot;
    try {
      snapshot = _captureSaveSnapshot();
    } catch (error, stackTrace) {
      AppLogger.error(
        'Failed to capture note state before locking',
        error,
        stackTrace,
      );
      return Future<void>.error(error, stackTrace);
    }

    _pendingLockPin = password;
    if (mounted) {
      setState(() => _isLockQueued = true);
    } else {
      _isLockQueued = true;
    }

    final operation = _saveTail.then((_) async {
      if (!await _persistSnapshot(snapshot) ||
          (!_savedAsCopy && !_note.locked)) {
        if (snapshot.content == _savedEditorContent || snapshot.isEmpty) {
          _pendingLockPin = null;
        }
        throw const NoteLockException('The note could not be locked');
      }
    });
    _pendingLockOperation = operation;
    _saveTail = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    unawaited(
      operation.then<void>(
        (_) => _finishQueuedLock(operation),
        onError: (Object _, StackTrace _) => _finishQueuedLock(operation),
      ),
    );
    return operation;
  }

  void _finishQueuedLock(Future<void> operation) {
    if (!identical(_pendingLockOperation, operation)) return;
    _pendingLockOperation = null;
    if (mounted) {
      setState(() => _isLockQueued = false);
    } else {
      _isLockQueued = false;
    }
  }

  Future<void> _enqueueLockRemoval(String password) {
    final pending = _pendingLockRemovalOperation;
    if (pending != null) return pending;

    _changeTimer?.cancel();
    late final _NoteEditorSaveSnapshot snapshot;
    try {
      snapshot = _captureSaveSnapshot();
    } catch (error, stackTrace) {
      AppLogger.error(
        'Failed to capture note state before removing its lock',
        error,
        stackTrace,
      );
      return Future<void>.error(error, stackTrace);
    }

    if (mounted) {
      setState(() => _isLockRemovalQueued = true);
    } else {
      _isLockRemovalQueued = true;
    }

    final operation = _saveTail.then((_) async {
      if (!await _persistSnapshot(snapshot)) {
        throw const NoteLockRemovalException(
          'The latest editor changes could not be saved before removing the lock',
        );
      }
      if (!_savedAsCopy) await _note.removeLock(password);
    });
    _pendingLockRemovalOperation = operation;
    _saveTail = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    unawaited(
      operation.then<void>(
        (_) => _finishQueuedLockRemoval(operation),
        onError: (Object _, StackTrace _) =>
            _finishQueuedLockRemoval(operation),
      ),
    );
    return operation;
  }

  void _finishQueuedLockRemoval(Future<void> operation) {
    if (!identical(_pendingLockRemovalOperation, operation)) return;
    _pendingLockRemovalOperation = null;
    if (mounted) {
      setState(() => _isLockRemovalQueued = false);
    } else {
      _isLockRemovalQueued = false;
    }
  }

  Future<bool> _saveAsCopy(_NoteEditorSaveSnapshot snapshot) async {
    if (_choosingLockPin ||
        (_note.locked && (_note.password?.isEmpty ?? true))) {
      return false;
    }
    _savingAsCopy = true;
    if (mounted) {
      setState(() => _controller.readOnly = true);
      snapshot = _captureSaveSnapshot();
    }
    final originals = _note.attachments;
    List<NoteAttachment> attachments = const [];
    Note? copy;
    var saved = false;
    try {
      if (snapshot.isEmpty && originals.isEmpty) {
        _savedEditorContent = snapshot.content;
        _savingAsCopy = false;
        if (mounted) setState(() => _controller.readOnly = _cannotEdit);
        return true;
      }
      final password = _note.locked ? _note.password : _pendingLockPin;
      if (!_note.locked) {
        attachments = password == null
            ? await NoteEditorActionService.copyAttachments(originals)
            : NoteEditorActionService.cloneAttachments(originals);
      }
      copy = Note(
        syncId: _note.id == null ? null : _lockDraftId,
        title: snapshot.title,
        content: snapshot.content,
        plainText: snapshot.plainText,
        labels: _note.labels,
        color: _note.color,
        attachments: attachments,
      );
      if (password == null) {
        saved = await copy.save() >= 0;
      } else {
        await copy.lock(password, draftId: _lockDraftId);
        saved = copy.id != null;
      }
    } catch (error, stackTrace) {
      AppLogger.error('Saving edits as a new note', error, stackTrace);
    }
    final stored = saved ? true : await _isStored(copy);
    _savingAsCopy = false;
    if (stored != true) {
      if (stored == false) {
        await NoteEditorActionService.discardCopiedFiles(
          originals,
          attachments,
        );
      }
      if (mounted) setState(() => _controller.readOnly = _cannotEdit);
      return false;
    }
    _pendingLockPin = null;
    _savedAsCopy = true;
    _savedEditorContent = snapshot.content;
    snackbar(currentAppLocalizations().noteEditsSavedAsCopy, Colors.orange);
    if (mounted) setState(() => _controller.readOnly = true);
    return true;
  }

  static Future<bool?> _isStored(Note? note) async {
    final identity = note?.syncId;
    if (identity == null || identity.isEmpty) return false;
    try {
      final rows = await AppState.db.query(
        Note.model,
        columns: ['id'],
        where: 'sync_id = ?',
        whereArgs: [identity],
        limit: 1,
      );
      return rows.isNotEmpty;
    } catch (_) {
      return null;
    }
  }

  void _markStored(_NoteEditorSaveSnapshot captured) {
    final last = _lastStored?.snapshot;
    _lastStored = (
      snapshot: last != null && last.capture > captured.capture
          ? last
          : captured,
      captures: _captures,
    );
  }

  Future<bool> _persistSnapshot(_NoteEditorSaveSnapshot snapshot) async {
    if (!await _storeSnapshot(snapshot)) return false;
    await _discardLockDraft();
    return true;
  }

  Future<bool> _storeSnapshot(_NoteEditorSaveSnapshot snapshot) async {
    if (_savedAsCopy) return true;
    final lockPin = _pendingLockPin;
    if (lockPin == null &&
        !_note.locked &&
        snapshot.content == _initialDraftContent &&
        _note.attachments.isEmpty) {
      if (_note.id == null || snapshot.baseContent == null) return true;
      try {
        final result = await _note.delete(
          expectedDraftContent: snapshot.baseContent,
        );
        return result >= 0;
      } catch (error, stackTrace) {
        AppLogger.error('Error deleting unchanged note', error, stackTrace);
        return false;
      }
    }

    if (_note.isEmpty && snapshot.isEmpty) {
      return true;
    }

    if (lockPin == null && _savedEditorContent == snapshot.content) {
      return true;
    }

    try {
      var current = snapshot;
      var captured = snapshot;
      for (var attempt = 0; ; attempt++) {
        try {
          if (lockPin != null) {
            await _note.lock(
              lockPin,
              edit: (
                title: current.title,
                content: current.content,
                plainText: current.plainText,
                baseContent: current.baseContent,
              ),
              draftId: _lockDraftId,
            );
            _pendingLockPin = null;
          } else {
            final result = await _note.saveEditorSnapshot(
              title: current.title,
              content: current.content,
              plainText: current.plainText,
              expectedStoredContent: current.baseContent,
            );
            if (result < 0) return false;
          }
          _savedEditorContent = current.content;
          _baseStoredContent = current.content;
          _baseStoredTitle = current.title;
          _markStored(captured);
          return true;
        } on NoteEditorBaseChanged {
          if (attempt >= 4) {
            AppLogger.log('Note ${_note.id} kept unsaved: merge unavailable');
            if (mounted) snackbar(context.l10n.errorSavingNote, Colors.red);
            return false;
          }
          if (mounted && await _mergeStoredRevision(adoptMetadata: true)) {
            current = captured = _captureSaveSnapshot();
            if (lockPin == null && _savedEditorContent == current.content) {
              _markStored(captured);
              return true;
            }
            continue;
          }
          if (!mounted) {
            final merged = await _mergeSnapshotWithoutEditor(current);
            if (merged != null) {
              current = merged;
              if (lockPin == null && _savedEditorContent == current.content) {
                _markStored(captured);
                return true;
              }
              continue;
            }
          }
          if (lockPin != null && _savedEditorContent == current.content) {
            return false;
          }
          if (await _note.readStoredEditorState() == null &&
              await _saveAsCopy(current)) {
            return true;
          }
          AppLogger.log('Note ${_note.id} kept unsaved: merge unavailable');
          if (mounted) snackbar(context.l10n.errorSavingNote, Colors.red);
          return false;
        }
      }
    } catch (error, stackTrace) {
      AppLogger.error('Error saving note', error, stackTrace);
      if (mounted) {
        snackbar(context.l10n.errorSavingNote, Colors.red);
      }
      return false;
    }
  }

  /// False if the note could not be saved and stays open.
  Future<bool> _closeEditor([Object? result]) =>
      _closing ??= _saveAndPop(result).whenComplete(() => _closing = null);

  Future<bool> _saveAndPop(Object? result) async {
    if (_isClosing || _allowPop) return true;

    _changeTimer?.cancel();
    _cancelChecklistPopupAutoHide();
    FocusManager.instance.primaryFocus?.unfocus();
    if (mounted) {
      setState(() => _isClosing = true);
    }

    final saved = await _enqueueSave();
    if (!saved) {
      _cancelCloseAfterFailure();
      return false;
    }

    if (AppState.forgetLockedNotePassword && _note.locked) {
      try {
        await _note.clearPassword();
      } catch (error, stackTrace) {
        AppLogger.error(
          'Failed to restore protected note state before closing',
          error,
          stackTrace,
        );
        _cancelCloseAfterFailure();
        return false;
      }
    }

    if (!mounted) return true;
    setState(() => _allowPop = true);
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) {
      Navigator.of(context).pop(result);
    }
    return true;
  }

  void _cancelCloseAfterFailure() {
    if (!mounted) return;
    setState(() {
      _isClosing = false;
      _allowPop = false;
    });
    snackbar(context.l10n.errorSavingNote, Colors.red);
  }

  Future<void> _pickNoteColor() async {
    final restoreEditorFocus = _focusNode.hasFocus;
    _focusNode.unfocus();
    final color = await colorPicker(
      context,
      context.l10n.pickNoteColor,
      _note.color,
    );
    if (restoreEditorFocus && mounted) _focusNode.requestFocus();
    if (color == null || !mounted) return;
    await _changeMetadata((note) => note.color = color);
    if (mounted) setState(() => _backgroundColor = _note.color);
  }

  Future<void> _changeMetadata(void Function(Note note) change) async {
    try {
      await _note.updateMetadata(change);
    } catch (error, stackTrace) {
      AppLogger.error('Failed to change note metadata', error, stackTrace);
      if (mounted) snackbar(context.l10n.errorSavingNote, Colors.red);
    }
    if (mounted) setState(() {});
  }

  Future<void> _editReminder() async {
    final selected = await reminder(context, initialReminder: _note.reminder);
    if (selected == null) return;
    final result = await _note.setReminder(selected);
    if (!mounted) return;
    if (result.persisted) {
      _shownDueReminderOccurrences.clear();
      setState(() {});
    }
    ReminderScheduleResultPresenter.instance.show(context, result);
    if (result.delivery?.state == ReminderDeliveryState.scheduled) {
      unawaited(
        ReviewPromptService.instance.recordPositiveMilestone(
          ReviewMilestone.reminderScheduled,
        ),
      );
    }
  }

  void _togglePinned() {
    final pinned = !_note.pinned;
    unawaited(_changeMetadata((note) => note.pinned = pinned));
    setState(() {});
  }

  Future<void> _editLabels() async {
    final initial = _note.labels?.split(',').toSet() ?? <String>{};
    final selectedLabels = await labels(
      context,
      mode: Labels.labelsModeSelect,
      initiallySelected: initial.toList(),
    );
    if (selectedLabels == null || !mounted) return;
    final selected = selectedLabels.toSet();
    final removed = initial.difference(selected);
    final added = selected.difference(initial);
    await _changeMetadata((note) {
      final current =
          note.labels?.split(',').where((label) => label.isNotEmpty).toSet() ??
          <String>{};
      note.labels =
          (current
                ..removeAll(removed)
                ..addAll(added))
              .join(',');
    });
  }

  Future<void> _fetchMetadata(String url) async {
    if (_linkMetadata?.url == url) return;

    // Check cache first
    if (_metadataCache.containsKey(url)) {
      if (mounted) {
        setState(() {
          _linkMetadata = _metadataCache[url];
          _isLoadingMetadata = false;
        });
      }
      return;
    }

    setState(() {
      _isLoadingMetadata = true;
      _linkMetadata = null;
    });

    try {
      final data = await MetadataFetch.extract(url);
      if (data != null) {
        // Update cache
        _metadataCache[url] = data;
        if (_metadataCache.length > _maxCacheSize) {
          _metadataCache.remove(_metadataCache.keys.first);
        }
      }

      if (mounted && _linkUrl == url) {
        setState(() {
          _linkMetadata = data;
          _isLoadingMetadata = false;
        });
      }
    } catch (e) {
      if (mounted && _linkUrl == url) {
        setState(() {
          _isLoadingMetadata = false;
        });
      }
    }
  }

  /// Finds a link at or near the given position, but not across whitespace
  /// Shows link preview if:
  /// - [cursor]{text with link} - cursor directly before link text
  /// - {text with link}[cursor] - cursor directly after link text
  /// Does NOT show if there's whitespace between cursor and link
  String? _findNearbyLink(int position) {
    final doc = _controller.document;
    final docLength = doc.length;
    final plainText = doc.toPlainText();

    // Check current position (cursor is before this character)
    // This handles: [cursor]{text with link}
    if (position >= 0 && position < docLength) {
      final styles = doc.collectStyle(position, 1);
      final link = styles.attributes[Attribute.link.key]?.value;
      if (link != null) return link;
    }

    // Check position before (cursor is after this character)
    // This handles: {text with link}[cursor]
    // But NOT: {text with link}<whitespace>[cursor]
    final posBefore = position - 1;
    if (posBefore >= 0 && posBefore < plainText.length) {
      // Check if the character before cursor is NOT whitespace
      final charBefore = plainText[posBefore];
      if (!_isWhitespace(charBefore)) {
        final styles = doc.collectStyle(posBefore, 1);
        final link = styles.attributes[Attribute.link.key]?.value;
        if (link != null) return link;
      }
    }

    return null;
  }

  bool _isWhitespace(String char) {
    return char == ' ' || char == '\n' || char == '\t' || char == '\r';
  }

  void _didChangeSelection() {
    final selection = _controller.selection;
    final position = selection.baseOffset;
    _checklistPromptController.updateBlock(_checklistBlockAtCaret);
    _checklistPromptController.updateInteraction(
      hasFocus: _focusNode.hasFocus,
      hasCollapsedSelection: _hasCollapsedChecklistSelection,
    );

    // First check exact position
    final styles = _controller.getSelectionStyle();
    String? link = styles.attributes[Attribute.link.key]?.value;

    // If no link at exact position, check nearby
    link ??= _findNearbyLink(position);

    if (link != _linkUrl) {
      setState(() {
        _linkUrl = link;
      });
      if (link != null) {
        _fetchMetadata(link);
      }
    } else {
      setState(() {});
    }
    _scheduleChecklistPopupLayout();
  }

  Widget _buildLinkPreview(Color backgroundColor, Color foregroundColor) {
    if (_linkUrl == null) return const SizedBox.shrink();

    // Check if this is an audio link
    final isAudioLink = _linkUrl!.startsWith('audio://');

    // Use theme-aware colors for the link preview
    final isDarkBackground = isDark(backgroundColor);
    final previewBgColor = isDarkBackground
        ? Colors.white.withValues(alpha: 0.1)
        : Colors.black.withValues(alpha: 0.05);

    // For audio links, find the matching recording by index
    NoteRecording? audioRecording;
    if (isAudioLink) {
      final indexStr = _linkUrl!.substring(8); // Remove 'audio://'
      final index = int.tryParse(indexStr);
      if (index != null) {
        audioRecording = _getRecordingByIndex(index);
      }
    }

    void onTapLink() async {
      if (isAudioLink && audioRecording != null) {
        _scrollToAndPlayAudio(audioRecording.src);
      } else if (!isAudioLink) {
        final uri = Uri.parse(_linkUrl!);
        if (await canLaunchUrl(uri)) {
          await launchUrl(uri, mode: LaunchMode.externalApplication);
        }
      }
    }

    return Material(
      key: const ValueKey('note_editor_link_preview'),
      color: previewBgColor,
      child: Container(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(
              color: foregroundColor.withValues(alpha: 0.1),
              width: 1,
            ),
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: InkWell(
                onTap: onTapLink,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  child: Row(
                    children: [
                      if (isAudioLink)
                        Padding(
                          padding: const EdgeInsets.only(right: 12.0),
                          child: Icon(Icons.audiotrack, color: foregroundColor),
                        )
                      else if (_isLoadingMetadata)
                        Padding(
                          padding: const EdgeInsets.only(right: 12.0),
                          child: SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        )
                      else if (_linkMetadata?.image != null)
                        Padding(
                          padding: const EdgeInsets.only(right: 12.0),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: Image.network(
                              _linkMetadata!.image!,
                              width: 48,
                              height: 48,
                              fit: BoxFit.cover,
                              errorBuilder: (context, error, stackTrace) =>
                                  Icon(Icons.link, color: foregroundColor),
                            ),
                          ),
                        )
                      else
                        Padding(
                          padding: const EdgeInsets.only(right: 12.0),
                          child: Icon(Icons.link, color: foregroundColor),
                        ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (isAudioLink) ...[
                              Text(
                                audioRecording?.title ??
                                    context.l10n.audioRecording,
                                style: TextStyle(
                                  color: foregroundColor,
                                  fontWeight: FontWeight.bold,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              Text(
                                _formatDuration(audioRecording?.length ?? 0),
                                style: TextStyle(
                                  color: foregroundColor.withValues(alpha: 0.8),
                                  fontSize: 12,
                                ),
                              ),
                            ] else ...[
                              Text(
                                _linkMetadata?.title ?? _linkUrl!,
                                style: TextStyle(
                                  color: foregroundColor,
                                  fontWeight: FontWeight.bold,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              if (_linkMetadata?.description != null)
                                Text(
                                  _linkMetadata!.description!,
                                  style: TextStyle(
                                    color: foregroundColor.withValues(
                                      alpha: 0.8,
                                    ),
                                    fontSize: 12,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              Text(
                                _linkUrl!,
                                style: TextStyle(
                                  color: Colors.blue,
                                  decoration: TextDecoration.underline,
                                  fontSize: 12,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (isAudioLink && audioRecording != null)
              IconButton(
                icon: Icon(
                  Icons.play_circle_outline,
                  size: 24,
                  color: foregroundColor,
                ),
                onPressed: () {
                  _scrollToAndPlayAudio(audioRecording!.src);
                },
              ),
            IconButton(
              icon: Icon(Icons.close, size: 20, color: foregroundColor),
              onPressed: () {
                setState(() {
                  _linkUrl = null;
                });
              },
            ),
          ],
        ),
      ),
    );
  }

  String _formatDuration(int seconds) {
    final minutes = seconds ~/ 60;
    final remainingSeconds = seconds % 60;
    return '${minutes.toString().padLeft(2, '0')}:${remainingSeconds.toString().padLeft(2, '0')}';
  }

  void _controllerChangesListener(DocChange event) {
    _invalidateFindForDocumentChange();
    // Always set the save timer for any document change (including cascade/bubble)
    _scheduleAutosave();
    _updateChecklistProgress();
    _scheduleChecklistEligibilityRefresh();

    // Skip checkbox processing if we're applying checkbox cascade/bubble changes
    if (_isApplyingCheckboxChanges) return;
    if (event.source == ChangeSource.remote) return;

    // Handle nested checkbox cascade/bubble logic
    // Fire-and-forget with error handling
    _handleCheckboxChange(event).catchError((error) {
      // Log error but don't crash - checkbox cascade is non-critical
      debugPrint('Checkbox cascade error: $error');
    });
  }

  void _updateChecklistProgress() {
    final next = _checklistDeltaCodec.checklistProgress(_controller.document);
    if (_checklistProgress.value == next) return;
    _checklistProgress.value = next;
  }

  /// Handle nested checkbox cascade (parent→children) and bubble (children→parent) logic
  Future<void> _handleCheckboxChange(DocChange event) async {
    // Prevent re-entry while dialog is showing or changes are being applied
    if (_isHandlingCheckboxChange || _isApplyingCheckboxChanges) return;

    // Detect if a checkbox was toggled
    final changeResult = _checkboxService.detectChange(
      event.before,
      event.change,
    );

    if (changeResult == null) return;

    _isHandlingCheckboxChange = true;
    try {
      // Parse the checkbox tree
      final nodes = _checkboxService.parseCheckboxTree(_controller.document);
      if (nodes.isEmpty) return;

      // Find the node that was changed
      final nodeIndex = _checkboxService.getNodeIndexAtOffset(
        changeResult.offset,
      );
      if (nodeIndex == null) return;

      final isChecking = changeResult.isChecked;

      // Check if this checkbox was auto-updated via bubble-up
      // If so, skip cascade confirmation (it was an indirect update)
      final wasBubbleUpdated = _bubbleUpdatedOffsets.remove(
        changeResult.offset,
      );

      if (!wasBubbleUpdated) {
        // Check for cascade (parent has children that need updating)
        final cascadeTargets = _checkboxService.getCascadeTargets(
          nodeIndex,
          isChecking,
          nodes,
        );

        if (cascadeTargets.isNotEmpty && mounted) {
          // Show confirmation dialog
          final confirmed = await showCheckboxCascadeDialog(
            context,
            isChecking: isChecking,
            affectedCount: cascadeTargets.length,
          );

          // Check mounted after async gap
          if (!mounted) return;

          if (confirmed) {
            // Re-parse tree in case document changed while dialog was showing
            final freshNodes = _checkboxService.parseCheckboxTree(
              _controller.document,
            );
            final freshNodeIndex = _checkboxService.getNodeIndexAtOffset(
              changeResult.offset,
            );

            if (freshNodeIndex != null) {
              final freshCascadeTargets = _checkboxService.getCascadeTargets(
                freshNodeIndex,
                isChecking,
                freshNodes,
              );

              // Apply cascade changes
              _isApplyingCheckboxChanges = true;
              try {
                _checkboxService.applyCheckboxChanges(
                  _controller,
                  freshCascadeTargets,
                  isChecking,
                );
              } finally {
                _isApplyingCheckboxChanges = false;
              }
            }
          } else {
            // User cancelled - revert the parent checkbox
            _isApplyingCheckboxChanges = true;
            try {
              _controller.formatText(
                changeResult.offset,
                0,
                changeResult.wasChecked
                    ? Attribute.checked
                    : Attribute.unchecked,
              );
              _checkboxService.invalidateCache();
            } finally {
              _isApplyingCheckboxChanges = false;
            }
            return; // Don't proceed with bubble logic
          }
        }
      }

      // Check mounted before bubble logic
      if (!mounted) return;

      // Check for bubble (all siblings checked → check parent, or any sibling unchecked → uncheck parent)
      // Re-parse the tree after potential cascade changes
      final updatedNodes = _checkboxService.parseCheckboxTree(
        _controller.document,
      );
      final updatedNodeIndex = _checkboxService.getNodeIndexAtOffset(
        changeResult.offset,
      );

      if (updatedNodeIndex != null) {
        final bubbleTargets = _checkboxService.getBubbleTargets(
          updatedNodeIndex,
          isChecking,
          updatedNodes,
        );

        if (bubbleTargets.isNotEmpty) {
          _isApplyingCheckboxChanges = true;
          try {
            for (final target in bubbleTargets) {
              // Track this offset as auto-updated via bubble-up
              // Limit set size to prevent memory leak from stale offsets
              if (_bubbleUpdatedOffsets.length > 100) {
                _bubbleUpdatedOffsets.clear();
              }
              _bubbleUpdatedOffsets.add(target.offset);
              _controller.formatText(
                target.offset,
                0,
                target.newState ? Attribute.checked : Attribute.unchecked,
              );
            }
            _checkboxService.invalidateCache();
          } finally {
            _isApplyingCheckboxChanges = false;
          }
        }
      }
    } finally {
      _isHandlingCheckboxChange = false;
      // DON'T clear _bubbleUpdatedOffsets here!
      // Stream events are async - bubble updates trigger listener calls AFTER this finally block.
      // The .remove() call in wasBubbleUpdated handles cleanup.
      // Full clear only happens in dispose().
    }
  }

  /// Handles the "Paste as" menu action with proper mounted checks
  Future<void> _handlePasteAs(BuildContext context) async {
    // Capture navigator before async gap to avoid using stale context
    final navigator = Navigator.of(context);
    final pasteController = _embedEditing.controller ?? _controller;
    bool canPaste() =>
        mounted &&
        !pasteController.readOnly &&
        (identical(pasteController, _controller) ||
            identical(pasteController, _embedEditing.controller));

    final result = await showPasteOptions(context);

    if (!context.mounted || !canPaste()) return;

    switch (result) {
      case PasteCancelled():
        // User cancelled, do nothing
        break;

      case PastePlainText(:final text):
        try {
          insertPlainTextIntoController(pasteController, text);
          snackbar(context.l10n.pastedAsPlainText, Colors.green);
        } catch (error, stackTrace) {
          AppLogger.error('Failed to paste plain text', error, stackTrace);
          snackbar(context.l10n.somethingWentWrongTryAgain, Colors.red);
        }
        break;

      case PasteFormattedPreview(:final markdownText):
        // Navigate to preview page using captured navigator
        final document = await navigator.push<Document>(
          MaterialPageRoute(
            builder: (context) => ContentPreviewPage(
              title: context.l10n.pastedContent,
              content: markdownText,
              isMarkdown: true,
              insertMode: true,
            ),
          ),
        );

        if (!context.mounted || !canPaste()) return;

        if (document != null) {
          try {
            insertDocumentIntoController(pasteController, document);
            snackbar(context.l10n.contentInserted, Colors.green);
          } catch (error, stackTrace) {
            AppLogger.error(
              'Failed to insert pasted content',
              error,
              stackTrace,
            );
            snackbar(context.l10n.somethingWentWrongTryAgain, Colors.red);
          }
        }
        break;
    }
  }

  Widget _buildNoteOverflowMenu(Set<NoteEditorMenuAction> actions) {
    return NoteEditorOverflowMenu(
      note: _note,
      lockBusy: _isLockQueued || _isLockRemovalQueued,
      onArchivedChanged: (value) => unawaited(_setArchived(value)),
      onReadOnlyChanged: _cannotEditAfterRecovery
          ? null
          : (value) => unawaited(_setReadOnly(value)),
      onLockedChanged: _cannotEditAfterRecovery
          ? null
          : (value) => unawaited(_setLocked(value)),
      onSaveAs: () => showExportOptions(context, _note, _controller),
      onCopyAs: () => showCopyOptions(context, _note, _controller),
      onPasteAs: () => unawaited(_handlePasteAs(context)),
      onShare: () => unawaited(_shareCurrentNote()),
      onDuplicate: () => unawaited(_duplicateCurrentNote()),
      onDelete: () => unawaited(_moveCurrentNoteToTrash()),
      onColor: actions.contains(NoteEditorMenuAction.color)
          ? () => unawaited(_pickNoteColor())
          : null,
      onLabels: actions.contains(NoteEditorMenuAction.labels)
          ? () => unawaited(_editLabels())
          : null,
      onReminder: actions.contains(NoteEditorMenuAction.reminder)
          ? () => unawaited(_editReminder())
          : null,
      onPin: actions.contains(NoteEditorMenuAction.pin) ? _togglePinned : null,
    );
  }

  Future<void> _setArchived(bool value) async {
    if (!await _enqueueSave()) return;
    await _changeMetadata((note) => note.archived = value);
  }

  Future<void> _setReadOnly(bool value) async {
    if (_cannotEditAfterRecovery || !await _enqueueSave()) return;
    if (_cannotEditAfterRecovery) return;
    await _changeMetadata((note) => note.readOnly = value);
    if (mounted) setState(() => _controller.readOnly = _cannotEdit);
  }

  Future<void> _setLocked(bool value) async {
    if (_cannotEditAfterRecovery) return;
    if (value) {
      if (_choosingLockPin) return;
      _choosingLockPin = true;
      _changeTimer?.cancel();
      _keepLockDraft();
      String? password;
      try {
        final lockedNotes = await Note.get(NoteType.locked);
        if (!mounted) return;
        final check = EntitlementGuard.canLockNote(
          lockedNotes.length,
          context.l10n,
        );
        if (!check.allowed) {
          showPaywall(
            context,
            feature: GatedFeature.lockNote,
            customMessage: check.denialReason,
          );
          return;
        }
        password = await showLockNoteDialog(context);
      } finally {
        _choosingLockPin = false;
        if (mounted && (password == null || password.isEmpty)) {
          _scheduleAutosave();
        }
      }
      if (password == null || password.isEmpty || !mounted) return;
      try {
        await _enqueueLock(password);
        if (mounted && !_savedAsCopy) {
          snackbar(context.l10n.noteLocked, Colors.green);
        }
      } catch (error, stackTrace) {
        AppLogger.error('Failed to lock note', error, stackTrace);
        if (mounted) {
          snackbar(context.l10n.somethingWentWrongTryAgain, Colors.red);
        }
      }
    } else {
      final password = _note.password ?? await showLockNoteDialog(context);
      if (password == null || password.isEmpty) return;
      try {
        await _enqueueLockRemoval(password);
        if (mounted && !_savedAsCopy) {
          snackbar(context.l10n.lockRemoved, Colors.green);
        }
      } catch (error, stackTrace) {
        AppLogger.error('Failed to remove note lock', error, stackTrace);
        if (mounted) {
          snackbar(context.l10n.somethingWentWrongTryAgain, Colors.red);
        }
      }
    }
    if (mounted) setState(() {});
  }

  Future<void> _shareCurrentNote() async {
    if (!await _enqueueSave() || !mounted) return;
    await showShareNoteDialog(context, _note);
  }

  Future<void> _duplicateCurrentNote() async {
    if (_note.id == null || !await _enqueueSave()) return;
    try {
      await NoteEditorActionService.duplicate(_note);
    } catch (error, stackTrace) {
      AppLogger.error('Duplicated note could not be locked', error, stackTrace);
      if (mounted) {
        snackbar(context.l10n.somethingWentWrongTryAgain, Colors.orange);
      }
      return;
    }
    if (mounted) snackbar(context.l10n.noteDuplicated, Colors.green);
  }

  Future<void> _moveCurrentNoteToTrash() async {
    if (_note.id == null || !await _enqueueSave()) return;
    await _note.moveToTrash();
    if (mounted) await _closeEditor();
  }
}

class _NoteEditorScrollSurface extends StatelessWidget {
  const _NoteEditorScrollSurface({
    super.key,
    required this.controller,
    required this.onTap,
    required this.child,
  });

  final ScrollController controller;
  final ValueChanged<Offset>? onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final onTap = this.onTap;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTapUp: onTap == null
          ? null
          : (details) => onTap(details.globalPosition),
      child: SingleChildScrollView(controller: controller, child: child),
    );
  }
}

class _NoteEditorMetadata extends StatelessWidget {
  const _NoteEditorMetadata({
    required this.updatedAt,
    required this.labels,
    required this.foregroundColor,
  });

  final DateTime? updatedAt;
  final String? labels;
  final Color foregroundColor;

  @override
  Widget build(BuildContext context) {
    final localUpdatedAt = updatedAt?.toLocal();
    final timestamp = localUpdatedAt == null
        ? null
        : '${MaterialLocalizations.of(context).formatMediumDate(localUpdatedAt)}, '
              '${TimeOfDay.fromDateTime(localUpdatedAt).format(context)}';
    final labelText = labels
        ?.split(',')
        .map((label) => label.trim())
        .where((label) => label.isNotEmpty)
        .join(', ');
    final hasTimestamp = timestamp != null;
    final hasLabels = labelText?.isNotEmpty ?? false;
    if (!hasTimestamp && !hasLabels) return const SizedBox.shrink();

    final style = Theme.of(context).textTheme.bodySmall
        ?.copyWith(color: foregroundColor.withValues(alpha: 0.55));
    return Padding(
      key: const ValueKey('note_editor_metadata'),
      padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 16, 8),
      child: Row(
        children: [
          if (hasTimestamp)
            Text(
              timestamp,
              key: const ValueKey('note_editor_metadata_timestamp'),
              style: style,
            ),
          if (hasTimestamp && hasLabels)
            Text(
              '  •  ',
              key: const ValueKey('note_editor_metadata_separator'),
              style: style,
            ),
          if (hasLabels)
            Expanded(
              child: Text(
                labelText!,
                key: const ValueKey('note_editor_metadata_labels'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style,
              ),
            ),
        ],
      ),
    );
  }
}

class _NoteEditorSaveSnapshot {
  final String title;
  final String content;
  final String? baseContent;
  final String? baseTitle;
  final int capture;
  _NoteEditorSaveSnapshot(
    this.title,
    this.content, {
    this.baseContent,
    this.baseTitle,
    this.capture = 0,
  });

  _NoteEditorSaveSnapshot derivedFrom(
    String? content,
    String? title,
    int capture,
  ) => _NoteEditorSaveSnapshot(
    this.title,
    this.content,
    baseContent: content,
    baseTitle: title,
    capture: capture,
  );

  // Most snapshots are compared only. Decode the captured value on demand
  // so deferred saves always derive text from the same immutable revision.
  late final List<dynamic> _delta = json.decode(content) as List<dynamic>;
  late final String plainText = noteDeltaPlainText(
    documentFromJsonSafe(_delta).toDelta().toJson(),
  ).trim();

  bool get isEmpty =>
      title.trim().isEmpty && noteDeltaPlainText(_delta).trim().isEmpty;
}
