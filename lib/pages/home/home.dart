import 'package:better_keep/services/iphone_duo.dart';
import 'package:better_keep/services/e2ee/secure_storage.dart';

import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:better_keep/components/bubble_menu.dart';
import 'package:better_keep/components/logo.dart';
import 'package:better_keep/components/note_display_options_button.dart';
import 'package:better_keep/dialogs/audio_recorder_dialog.dart';
import 'package:better_keep/dialogs/attachment_commit_dialog.dart';
import 'package:better_keep/dialogs/share_note_dialog.dart';
import 'package:better_keep/dialogs/snackbar.dart';
import 'package:better_keep/components/sync_progress_widget.dart';
import 'package:better_keep/components/user_avatar.dart';
import 'package:better_keep/config.dart';
import 'package:better_keep/models/note_image.dart';
import 'package:better_keep/models/note_recording.dart';
import 'package:better_keep/models/sketch.dart';
import 'package:better_keep/pages/setup_recovery_key_page.dart';
import 'package:better_keep/pages/sketch_page.dart';
import 'package:better_keep/services/app_install_service.dart';
import 'package:better_keep/services/camera_detection.dart';
import 'package:better_keep/services/camera_capture.dart';
import 'package:better_keep/services/e2ee/e2ee_service.dart';
import 'package:better_keep/services/auth_service.dart';
import 'package:better_keep/services/lock_draft_store.dart';
import 'package:better_keep/services/monetization/subscription_service.dart';
import 'package:better_keep/services/review_access.dart';
import 'package:better_keep/ui/paywall/paywall_sheet.dart';
import 'package:better_keep/services/cloud_operation.dart';
import 'package:better_keep/services/firebase_backend.dart';
import 'package:better_keep/services/image_attachment_preparation_service.dart';
import 'package:better_keep/utils/l10n_helper.dart';
import 'package:better_keep/utils/audio_content_utils.dart';
import 'package:better_keep/utils/utils.dart';
import 'package:better_keep/utils/logger.dart';
import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as path;
import 'package:better_keep/components/animated_icon.dart';
import 'package:better_keep/dialogs/delete_dialog.dart';
import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/note_sort.dart';
import 'package:better_keep/pages/home/notes.dart';
import 'package:better_keep/pages/home/home_layout.dart';
import 'package:better_keep/pages/home/note_pane.dart';
import 'package:better_keep/pages/home/sidebar.dart';
import 'package:better_keep/pages/user_page.dart';
import 'package:better_keep/services/note_sync_service.dart';
import 'package:better_keep/services/note_sort_service.dart';
import 'package:better_keep/services/reminder_navigation_service.dart';
import 'package:better_keep/state.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

class Home extends StatefulWidget {
  final ImageAttachmentPreparationService? imageAttachmentPreparationService;

  const Home({super.key, this.imageAttachmentPreparationService});

  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with TickerProviderStateMixin {
  late bool _usePersistentSidebar;
  late bool _selectionMode;
  bool _closingNote = false;
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  final _libraryHasNotes = ValueNotifier(true);
  final GlobalKey<NotesState> _notesKey = GlobalKey<NotesState>();

  bool _shouldAnimateIcon = false;
  bool _searchMode = false;
  bool _shrinkDrawer = false;
  bool _hasPendingApprovals = false;
  bool _recoveryPromptShown = false;
  int _approvalCheckGeneration = 0;
  bool _isBubbleMenuOpen = false;

  bool get _selectedNotesPinned {
    return !AppState.selectedNotes.any((note) => !note.pinned);
  }

  set _selectedNotesPinned(bool val) =>
      _changeSelectedNotes((note) => note.pinned = val);

  set _selectedNotesArchived(bool val) =>
      _changeSelectedNotes((note) => note.archived = val);

  void _changeSelectedNotes(void Function(Note note) change) {
    for (final note in AppState.selectedNotes) {
      unawaited(
        note
            .updateMetadata(change)
            .then<void>(
              (_) {},
              onError: (Object error, StackTrace stackTrace) {
                AppLogger.error('Failed to change a note', error, stackTrace);
                if (!mounted) return;
                snackbar(context.l10n.errorSavingNote, Colors.red);
              },
            ),
      );
    }
    AppState.selectedNotes = [];
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _usePersistentSidebar = hasRoomForHomeSidebar(MediaQuery.of(context));
  }

  @override
  void initState() {
    _selectionMode = AppState.selectedNotes.isNotEmpty;

    _searchFocusNode.addListener(() {
      setState(() {
        _shouldAnimateIcon = true;
        _searchMode = _searchFocusNode.hasFocus || _searchStaysBesideNote;
      });
    });

    _searchController.addListener(() {
      setState(() {
        if (_searchController.text.isEmpty && !_searchFocusNode.hasFocus) {
          _searchMode = false;
        }
      });
    });

    AppState.subscribe("show_notes", _showNotesListener);
    AppState.subscribe("filter_labels", _showNotesListener);
    AppState.subscribe("current_folder", _showNotesListener);
    AppState.subscribe("selected_notes", _selectedNotesListener);
    NoteSortService().snapshots.addListener(_sortStateListener);

    // Listen for pending device approvals
    E2EEService.instance.deviceManager.pendingApprovals.addListener(
      _onPendingApprovalsChanged,
    );
    _checkPendingApprovals();

    // Listen for recovery key setup needed (after fresh E2EE setup)
    E2EEService.instance.needsRecoveryKeySetup.addListener(
      _onRecoveryKeySetupNeeded,
    );

    // Trigger sync when Home is first shown (fallback for post-approval sync)
    // This ensures notes load even if the E2EE status change listener missed the trigger
    _ensureSyncOnInit();

    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      ReminderNavigationService.instance.registerReadyHost(this);
      unawaited(LockDraftStore.recover());
      await _checkRecoveryKeySetup();
      if (mounted && kIsWeb) _showWebStartupAction();
    });
  }

  void _showWebStartupAction() {
    if (FirebaseBackend.isConfigured &&
        !AuthService.sessionInvalid.value &&
        AuthService.currentUser != null &&
        !ReviewAccess.isCloudMutationBlockedFor(AuthService.currentUser) &&
        SubscriptionService.instance.takePricingUpgrade()) {
      unawaited(showPaywall(context));
      return;
    }

    final info = AppInstallService.instance.getInstallInfo();
    if (info == null) return;

    if (info.shouldShowInstallPrompt) {
      // Double-check we actually have something to offer before showing dialog
      final hasContent =
          info.isIOS || info.isAndroid || info.isWindows || info.canInstallPWA;
      if (!hasContent) return;

      AppInstallService.instance.markPromptShown();
      _showInstallPromptDialog(info);
    }
  }

  /// Show install prompt dialog based on platform
  void _showInstallPromptDialog(AppInstallInfo info) {
    showDialog(
      context: context,
      builder: (context) {
        IconData icon;
        String title;
        String message;
        String actionLabel;
        VoidCallback? onAction;

        if (info.isIOS) {
          icon = Icons.apple;
          title = context.l10n.installBetterKeep;
          message = context.l10n.iosAppAvailable;
          actionLabel = context.l10n.openAppStore;
          onAction = () {
            Navigator.pop(context);
            launchUrl(
              Uri.parse(appStoreUrl),
              mode: LaunchMode.externalApplication,
            );
          };
        } else if (info.isAndroid) {
          icon = Icons.android;
          title = context.l10n.getTheAndroidApp;
          message = context.l10n.androidAppAvailable;
          actionLabel = context.l10n.openPlayStore;
          onAction = () {
            Navigator.pop(context);
            launchUrl(
              Uri.parse(playStoreUrl),
              mode: LaunchMode.externalApplication,
            );
          };
        } else if (info.isWindows) {
          icon = Icons.desktop_windows;
          title = context.l10n.getTheWindowsApp;
          message = context.l10n.windowsAppAvailable;
          actionLabel = context.l10n.openMicrosoftStore;
          onAction = () {
            Navigator.pop(context);
            launchUrl(
              Uri.parse(microsoftStoreUrl),
              mode: LaunchMode.externalApplication,
            );
          };
        } else if (info.canInstallPWA) {
          icon = Icons.install_desktop;
          title = context.l10n.installBetterKeep;
          message = context.l10n.installForQuickAccess;
          actionLabel = context.l10n.install;
          onAction = () async {
            Navigator.pop(context);
            await AppInstallService.instance.triggerPWAInstall();
          };
        } else {
          // Nothing to offer - don't show dialog
          // This should never be reached due to guard in _checkInstallPrompt
          Navigator.pop(context);
          return const SizedBox.shrink();
        }

        return AlertDialog(
          icon: Icon(
            icon,
            size: 48,
            color: Theme.of(context).colorScheme.primary,
          ),
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () {
                AppInstallService.instance.markPromptDismissed();
                Navigator.pop(context);
              },
              child: Text(context.l10n.notNow),
            ),
            FilledButton(onPressed: onAction, child: Text(actionLabel)),
          ],
        );
      },
    );
  }

  void _ensureSyncOnInit() {
    if (E2EEService.instance.isCryptoReady &&
        !NoteSyncService().isSyncing.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && E2EEService.instance.isCryptoReady) {
          NoteSyncService().refresh();
        }
      });
    }
  }

  void _onPendingApprovalsChanged() {
    unawaited(_checkPendingApprovals());
  }

  Future<void> _checkPendingApprovals() async {
    if (!FirebaseBackend.isConfigured) return;
    final accountCurrent = AuthService.captureSession();
    final generation = ++_approvalCheckGeneration;
    bool current() =>
        mounted && accountCurrent() && generation == _approvalCheckGeneration;
    await bindBackgroundCloudOperation(
      current,
      () async {
        final pendingApprovals =
            E2EEService.instance.deviceManager.pendingApprovals.value;
        final isFirst =
            pendingApprovals.isNotEmpty &&
            await E2EEService.instance.deviceManager.isFirstDevice();
        if (!current()) return;
        setState(() => _hasPendingApprovals = isFirst);
      },
      onError: (error, stack) {
        AppLogger.error(
          'Could not check pending device approvals',
          error,
          stack,
        );
      },
    )();
  }

  void _onRecoveryKeySetupNeeded() {
    if (E2EEService.instance.needsRecoveryKeySetup.value) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _checkRecoveryKeySetup(),
      );
    }
  }

  Future<void> _checkRecoveryKeySetup() async {
    if (!mounted || _recoveryPromptShown) return;
    if (E2EEService.instance.needsRecoveryKeySetup.value) {
      _recoveryPromptShown = true;
      // Reset the flag
      E2EEService.instance.needsRecoveryKeySetup.value = false;

      // Show recovery key setup page
      if (mounted) {
        final result = await showSetupRecoveryKeyPage(
          context,
          legacyRecovery: E2EESecureStorage.instance.needsLegacyRecoverySetup,
        );
        if (result == true && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(context.l10n.recoveryKeySavedSuccessfully),
              backgroundColor: Colors.green,
            ),
          );
        } else if (result == false && mounted) {
          // Show a more prominent warning dialog for skipped recovery key
          await showDialog(
            context: context,
            builder: (context) => AlertDialog(
              icon: const Icon(
                Icons.warning_amber,
                color: Colors.orange,
                size: 48,
              ),
              title: Text(context.l10n.noRecoveryKey),
              content: Text(context.l10n.noRecoveryKeyWarning),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(context.l10n.iUnderstand),
                ),
              ],
            ),
          );
        }
      }
    }
  }

  @override
  void dispose() {
    ReminderNavigationService.instance.unregisterReadyHost(this);
    _libraryHasNotes.dispose();
    _searchController.dispose();
    _searchFocusNode.dispose();
    AppState.unsubscribe("show_notes", _showNotesListener);
    AppState.unsubscribe("filter_labels", _showNotesListener);
    AppState.unsubscribe("current_folder", _showNotesListener);
    AppState.unsubscribe("selected_notes", _selectedNotesListener);
    NoteSortService().snapshots.removeListener(_sortStateListener);
    E2EEService.instance.deviceManager.pendingApprovals.removeListener(
      _onPendingApprovalsChanged,
    );
    E2EEService.instance.needsRecoveryKeySetup.removeListener(
      _onRecoveryKeySetupNeeded,
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final showCreateButton =
        !_selectionMode && AppState.showNotes == NoteType.all && !_searchMode;
    final fabBottom =
        8.0 +
        (kIsWeb || Platform.isWindows || Platform.isMacOS || Platform.isLinux
            ? 16.0
            : 0.0);
    return PopScope(
      canPop: !_searchMode && !_selectionMode && AppState.currentFolder == null,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          return;
        }

        // First try to handle folder back navigation
        if (AppState.currentFolder != null) {
          AppState.currentFolder = null;
          return;
        }

        if (_selectionMode) {
          AppState.selectedNotes = [];
          return;
        }

        _searchController.clear();
        _searchFocusNode.unfocus();
        setState(() {
          _searchMode = false;
        });
      },
      child: Scaffold(
        appBar: _buildAppBar(),
        drawer: _usePersistentSidebar
            ? null
            : const Drawer(
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.zero),
                child: Sidebar(),
              ),
        body: SafeArea(
          top: false,
          bottom: false,
          child: LayoutBuilder(
            builder: (context, constraints) {
              return SizedBox(
                height: constraints.maxHeight,
                child: Stack(
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (_usePersistentSidebar)
                          AnimatedContainer(
                            duration: const Duration(milliseconds: 200),
                            width: _shrinkDrawer ? 80 : 240,
                            child: Sidebar(
                              persistent: true,
                              shrink: _shrinkDrawer,
                            ),
                          ),
                        Expanded(
                          child: Notes(
                            key: _notesKey,
                            onLibraryPresenceChanged: (hasNotes) =>
                                _libraryHasNotes.value = hasNotes,
                            searchMode: _searchMode,
                            searchQuery: _searchController.text,
                          ),
                        ),
                      ],
                    ),
                    // Dim overlay when bubble menu is open
                    if (_isBubbleMenuOpen)
                      Positioned.fill(
                        child: IgnorePointer(
                          child: AnimatedOpacity(
                            opacity: _isBubbleMenuOpen ? 1.0 : 0.0,
                            duration: const Duration(milliseconds: 200),
                            child: Container(
                              color: Colors.black.withValues(alpha: 0.3),
                            ),
                          ),
                        ),
                      ),
                    // Keep long status messages above the create button. The
                    // expanded creation menu takes priority over transient status.
                    ValueListenableBuilder<bool>(
                      valueListenable: _libraryHasNotes,
                      builder: (_, hasNotes, _) => SyncProgressWidget(
                        visible: !_isBubbleMenuOpen,
                        showActivity: !showsEmptyLibrarySync(
                          hasNotes: hasNotes,
                          searchMode: _searchMode,
                        ),
                        bottom: showCreateButton
                            ? fabBottom + _fabSize + 12
                            : 32,
                      ),
                    ),
                    // FAB with opacity/scale animation
                    Positioned(
                      right: 24,
                      bottom: fabBottom + MediaQuery.paddingOf(context).bottom,
                      child: AnimatedOpacity(
                        opacity: showCreateButton ? 1.0 : 0.0,
                        duration: const Duration(milliseconds: 200),
                        child: AnimatedScale(
                          scale: showCreateButton ? 1.0 : 0.0,
                          duration: const Duration(milliseconds: 200),
                          curve: Curves.easeOutBack,
                          child: IgnorePointer(
                            ignoring: !showCreateButton,
                            child: _buildBubbleMenu(),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  void _showNotesListener(dynamic payload) async {
    // Only the notes section has a search field, and so a way to end a search.
    if (AppState.showNotes != NoteType.all &&
        (_searchMode || _searchController.text.isNotEmpty)) {
      _searchController.clear();
      _searchMode = false;
    }
    setState(() {});
  }

  void _sortStateListener() {
    if (mounted) setState(() {});
  }

  void _selectedNotesListener(dynamic notes) {
    if (!_selectionMode && (notes as List).isNotEmpty) {
      final openNote = NotePaneHost.openNoteOf(context);
      final closing = NotePaneHost.closeNote(context);
      if (openNote != null) {
        unawaited(_closeBeforeActions(openNote, closing ?? Future.value(true)));
      }
    }
    setState(() {
      _selectionMode = (notes as List).isNotEmpty;
      _shouldAnimateIcon = true;
    });
  }

  /// Actions on selected notes wait for an editor that holds one of them, and
  /// are not offered if it could not be saved.
  Future<void> _closeBeforeActions(Note note, Future<bool> closing) async {
    _closingNote = true;
    var closed = false;
    try {
      closed = await closing;
    } finally {
      if (mounted) {
        setState(() => _closingNote = false);
        AppState.selectedNotes = [
          if (closed)
            for (final selected in AppState.selectedNotes)
              // The list may still hold the note as it was before its last edit.
              note.id != null && selected.id == note.id ? note : selected,
        ];
      }
    }
  }

  /// What opens from the search results takes the focus, but on an iPhone Duo
  /// the results can still be seen beside it. They also stay while a PIN is
  /// asked for, and while folded, for the list to have them when it unfolds.
  bool get _searchStaysBesideNote =>
      isIPhoneDuo &&
      _searchMode &&
      _searchController.text.isNotEmpty &&
      ModalRoute.of(context)?.isCurrent == false;

  PreferredSizeWidget _buildAppBar() {
    final leading = _buildLeading();
    final actions = _buildActions();
    // A 48px button in a 60px toolbar leaves the same 6px gutter on every edge.
    final buttonStyle =
        (IconButtonTheme.of(context).style ?? const ButtonStyle()).copyWith(
          fixedSize: const WidgetStatePropertyAll(Size.square(48)),
          padding: const WidgetStatePropertyAll(EdgeInsets.all(12)),
          iconSize: const WidgetStatePropertyAll(24),
          visualDensity: VisualDensity.standard,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        );
    return PreferredSize(
      preferredSize: const Size.fromHeight(60),
      child: IconButtonTheme(
        data: IconButtonThemeData(style: buttonStyle),
        child: AppBar(
          toolbarHeight: 60,
          leadingWidth: 60,
          titleSpacing: 6,
          actionsPadding: const EdgeInsets.symmetric(horizontal: 6),
          automaticallyImplyLeading: false,
          title: Row(
            children: [
              if (_usePersistentSidebar && !_selectionMode) ...[
                const Logo(),
                const SizedBox(width: 24),
              ],
              Expanded(child: _buildTitle()),
            ],
          ),
          leading: leading == null
              ? null
              : Padding(padding: const EdgeInsets.all(6), child: leading),
          actions: [
            for (var i = 0; i < actions.length; i++) ...[
              if (i > 0) const SizedBox(width: 8),
              _closingNote ? IgnorePointer(child: actions[i]) : actions[i],
            ],
          ],
        ),
      ),
    );
  }

  Widget? _buildLeading() {
    if (_searchMode && !_usePersistentSidebar) {
      return null;
    }

    if (_selectionMode) {
      return IconButton(
        onPressed: () {
          AppState.selectedNotes = [];
        },
        tooltip: context.l10n.close,
        icon: AnimatedMenuIcon(icon: AnimatedIcons.menu_close),
      );
    }

    return Builder(
      builder: (context) => IconButton(
        onPressed: () {
          if (_usePersistentSidebar) {
            setState(() {
              _shrinkDrawer = !_shrinkDrawer;
            });
          } else {
            Scaffold.of(context).openDrawer();
          }
        },
        icon: _shouldAnimateIcon
            ? AnimatedMenuIcon(icon: AnimatedIcons.close_menu)
            : AnimatedMenuIcon(
                icon: AnimatedIcons.home_menu,
                duration: Duration(seconds: 3),
                curve: Curves.easeIn,
              ),
      ),
    );
  }

  Widget _buildTitle() {
    if (_selectionMode) {
      return FittedBox(
        fit: BoxFit.scaleDown,
        alignment: AlignmentDirectional.centerStart,
        child: Text('${AppState.selectedNotes.length}'),
      );
    }

    if (AppState.showNotes == NoteType.all) {
      return _buildSearchField();
    }

    final systemTitle = _systemTitle;
    if (systemTitle != null) {
      return Text(systemTitle, maxLines: 1, overflow: TextOverflow.ellipsis);
    }

    if (_usePersistentSidebar) return const SizedBox.shrink();

    return Text(appLabel);
  }

  String? get _systemTitle => switch (AppState.showNotes) {
    NoteType.archived => context.l10n.archive,
    NoteType.trashed => context.l10n.trash,
    NoteType.reminder => context.l10n.reminders,
    _ => null,
  };

  Widget _buildSystemDisplayOptionsButton(String title) {
    final noteType = AppState.showNotes;
    return NoteDisplayOptionsButton(
      showViewOptions: false,
      orderContext: NoteOrderContext.system(noteType.name),
      contextLabel: title,
      onSortChanged: (mode) =>
          _notesKey.currentState?.handleSortModeChanged(mode),
    );
  }

  List<Widget> _buildActions() {
    if (_selectionMode) {
      return _buildSelectionActions();
    }

    if (_searchMode && !_usePersistentSidebar) {
      return [];
    }

    final systemTitle = _systemTitle;
    if ([NoteType.archived, NoteType.reminder].contains(AppState.showNotes)) {
      return [_buildSystemDisplayOptionsButton(systemTitle!)];
    }

    bool showRefresh = false;
    final platform = Theme.of(context).platform;
    if (kIsWeb ||
        platform == TargetPlatform.windows ||
        platform == TargetPlatform.linux ||
        platform == TargetPlatform.macOS) {
      showRefresh =
          !MediaQuery.of(context).size.shortestSide.isFinite ||
          MediaQuery.of(context).size.shortestSide > 600;
    }

    if (AppState.showNotes == NoteType.trashed) {
      return [
        if (showRefresh)
          SyncRefreshButton(onRefresh: _notesKey.currentState?.refresh),
        IconButton(
          onPressed: () async {
            final confirmation = await showDeleteDialog(
              context,
              title: context.l10n.deleteForever,
              message: context.l10n.deleteAllTrashForever,
            );

            if (confirmation != true) {
              return;
            }
            if (mounted) {
              final closing = NotePaneHost.closeNote(context);
              if (closing != null && !await closing) return;
            }

            final notesToDelete = await Note.get(NoteType.trashed);

            for (final note in notesToDelete) {
              await note.delete();
            }
          },
          tooltip: context.l10n.deleteForever,
          icon: Icon(Icons.delete_forever),
        ),
        _buildSystemDisplayOptionsButton(systemTitle!),
      ];
    }

    return [
      if (showRefresh)
        SyncRefreshButton(onRefresh: _notesKey.currentState?.refresh),
      IconButton(
        tooltip: context.l10n.user,
        padding: const EdgeInsets.all(4),
        onPressed: () => showPage(context, const UserPage()),
        icon: UserAvatar(
          size: 20,
          heroTag: 'user_avatar',
          showPendingBadge: _hasPendingApprovals,
          showProBorder: true,
        ),
      ),
    ];
  }

  List<Widget> _buildSelectionActions() {
    if (AppState.showNotes == NoteType.trashed) {
      return [
        IconButton(
          onPressed: () {
            for (final note in AppState.selectedNotes) {
              note.restoreFromTrash();
            }
            AppState.selectedNotes = [];
          },
          icon: Icon(Icons.restore),
        ),
        IconButton(
          onPressed: () async {
            final confirmation = await showDeleteDialog(
              context,
              title: context.l10n.deleteForever,
              message: context.l10n.deleteSelectedNotesForever(
                AppState.selectedNotes.length,
              ),
            );

            if (confirmation != true) {
              return;
            }

            for (final note in AppState.selectedNotes) {
              await note.delete();
            }

            AppState.selectedNotes = [];
          },
          tooltip: context.l10n.deleteForever,
          icon: Icon(Icons.delete_forever),
        ),
      ];
    }

    if (AppState.showNotes == NoteType.all) {
      return [
        // Share button - only show when exactly 1 note is selected
        if (AppState.selectedNotes.length == 1)
          IconButton(
            onPressed: () {
              final note = AppState.selectedNotes.first;
              showShareNoteDialog(context, note);
            },
            icon: const Icon(Icons.share),
            tooltip: context.l10n.share,
          ),
        IconButton(
          onPressed: () {
            _selectedNotesPinned = !_selectedNotesPinned;
          },
          icon: Icon(
            _selectedNotesPinned ? Icons.push_pin : Icons.push_pin_outlined,
          ),
        ),
        IconButton(
          onPressed: () {
            _selectedNotesArchived = true;
          },
          icon: Icon(Icons.archive),
        ),
        IconButton(
          onPressed: () {
            for (final note in AppState.selectedNotes) {
              note.moveToTrash();
            }
            AppState.selectedNotes = [];
          },
          icon: Icon(Icons.delete),
        ),
      ];
    }

    if (AppState.showNotes == NoteType.archived) {
      return [
        IconButton(
          onPressed: () {
            _selectedNotesArchived = false;
          },
          icon: Icon(Icons.unarchive),
        ),
        IconButton(
          onPressed: () {
            for (final note in AppState.selectedNotes) {
              note.moveToTrash();
            }
            AppState.selectedNotes = [];
          },
          icon: Icon(Icons.delete),
        ),
      ];
    }

    return [];
  }

  Widget _buildSearchField() {
    late String hintText;
    late BorderRadius borderRadius;
    BorderSide borderSide = BorderSide.none;
    BorderSide enabledBorderSide = BorderSide.none;
    BorderSide focusedBorderSide = BorderSide.none;

    if (_searchMode || _usePersistentSidebar) {
      hintText = context.l10n.search;
    } else {
      hintText = appLabel;
    }

    if (_usePersistentSidebar) {
      borderSide = BorderSide(color: Theme.of(context).colorScheme.outline);
      enabledBorderSide = BorderSide(
        color: Theme.of(context).colorScheme.outline,
      );
      focusedBorderSide = BorderSide(
        color: Theme.of(context).colorScheme.primary,
        width: 2.0,
      );
    }

    if (_usePersistentSidebar) {
      borderRadius = BorderRadius.circular(8);
    } else if (_searchMode) {
      borderRadius = BorderRadius.zero;
    } else {
      borderRadius = BorderRadius.circular(100);
    }

    return AnimatedAlign(
      alignment: Alignment.center,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        constraints: BoxConstraints(maxWidth: _searchMode ? 460 : 400),
        child: TextField(
          focusNode: _searchFocusNode,
          controller: _searchController,
          decoration: InputDecoration(
            filled: true,
            prefixIcon: _searchMode || _usePersistentSidebar
                ? const Icon(Icons.search)
                : Padding(
                    padding: const EdgeInsets.only(left: 12, right: 4),
                    child: Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: Image.asset(
                            'assets/better_keep-512.png',
                            width: 28,
                            height: 28,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.only(right: 12),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Text(
                                appLabel,
                                style: TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 18,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
            prefixIconConstraints: _searchMode || _usePersistentSidebar
                ? null
                : const BoxConstraints(minWidth: 0, minHeight: 0),
            hintText: _searchMode || _usePersistentSidebar ? hintText : null,
            hintStyle: _searchMode
                ? null
                : const TextStyle(fontWeight: FontWeight.w600, fontSize: 18),
            contentPadding: const EdgeInsets.symmetric(
              vertical: 0,
              horizontal: 16,
            ),
            border: OutlineInputBorder(
              borderRadius: borderRadius,
              borderSide: borderSide,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: borderRadius,
              borderSide: enabledBorderSide,
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: borderRadius,
              borderSide: focusedBorderSide,
            ),
            suffixIcon: _searchMode
                ? IconButton(
                    icon: Icon(Icons.clear),
                    onPressed: () {
                      _searchController.clear();
                      _searchFocusNode.unfocus();
                    },
                  )
                : null,
          ),
        ),
      ),
    );
  }

  static const double _fabSize = 64;

  Widget _buildBubbleMenu() {
    return BubbleMenu(
      fabIcon: Icons.add,
      fabSize: _fabSize,
      itemDistance: 110,
      itemSize: 56,
      onMenuStateChanged: (isOpen) {
        setState(() {
          _isBubbleMenuOpen = isOpen;
        });
      },
      onDefaultAction: () {
        openNote(context, _createNewNote(content: '[]'));
      },
      items: [
        BubbleMenuItem(
          icon: Icons.image,
          label: context.l10n.image,
          onTap: () => _createImageNote(),
        ),
        BubbleMenuItem(
          icon: Icons.mic,
          label: context.l10n.audio,
          onTap: () => _createAudioNote(),
        ),
        BubbleMenuItem(
          icon: Icons.draw,
          label: context.l10n.sketch,
          onTap: () => showPage(
            context,
            SketchPage(
              note: _createNewNote(),
              sketch: SketchData(
                backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
              ),
            ),
            allowFullScreen: true,
          ),
        ),
        BubbleMenuItem(
          icon: Icons.check_box_outlined,
          label: context.l10n.todo,
          onTap: () => _createTodoNote(),
        ),
      ],
    );
  }

  Note _createNewNote({String? title, String? content}) {
    final labels = <String>[];
    final Color color;
    final currentFolder = AppState.currentFolder;
    if (currentFolder != null) {
      if (currentFolder.labelName != null &&
          currentFolder.labelName!.isNotEmpty) {
        labels.add(currentFolder.labelName!);
      }

      if (currentFolder.color != null) {
        color = currentFolder.color!;
      } else {
        color = Colors.transparent;
      }
    } else {
      color = Colors.transparent;
    }

    return Note(
      title: title,
      content: content,
      labels: labels.join(','),
      color: color,
    );
  }

  /// Create a new audio note with recording
  Future<void> _createAudioNote() async {
    final result = await showDialog<AudioRecordingResult>(
      context: context,
      builder: (context) => const AudioRecorderDialog(),
    );

    if (result != null && mounted) {
      // Create note with title from transcription or "Audio Note"
      String? title;
      if (result.transcription != null && result.transcription!.isNotEmpty) {
        final words = result.transcription!
            .split(' ')
            .where((w) => w.isNotEmpty)
            .toList();
        if (words.isNotEmpty) {
          title = words.take(5).join(' ') + (words.length > 5 ? '...' : '');
        }
      }
      title ??= context.l10n.audioNote;

      // Create content with title and transcription with audio link
      final audioTitle = result.title ?? 'Audio Recording';
      final contentJson = createAudioNoteContentJson(
        title: title,
        transcription: result.transcription,
        audioTitle: audioTitle,
        recordingIndex: 0, // First recording in new note
      );

      final note = _createNewNote(title: title, content: contentJson);

      final recording = NoteRecording(
        src: result.path,
        title: audioTitle,
        length: result.length,
        transcript: result.transcription,
      );
      final added = await commitAttachmentWithRetry(
        context: context,
        sourcePath: result.path,
        commit: () => note.addRecording(recording),
      );
      if (!added || !mounted) return;

      if (mounted) {
        openNote(context, note);
      }
    }
  }

  /// Create a new image note
  Future<void> _createImageNote() async {
    // On desktop, directly pick from gallery
    if (isDesktop) {
      await _pickImageAndCreateNote(ImageSource.gallery);
      return;
    }

    // On web, check if camera is available
    if (kIsWeb) {
      final hasCamera = await hasCameraAvailable();
      if (!hasCamera) {
        await _pickImageAndCreateNote(ImageSource.gallery);
        return;
      }
    }

    // Show bottom sheet with camera/gallery options (mobile or web with camera)
    _showImageSourceBottomSheet();
  }

  void _showImageSourceBottomSheet() {
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.camera_alt),
                title: Text(context.l10n.camera),
                onTap: () {
                  Navigator.pop(ctx);
                  _pickImageAndCreateNote(ImageSource.camera);
                },
              ),
              ListTile(
                leading: const Icon(Icons.image),
                title: Text(context.l10n.gallery),
                onTap: () {
                  Navigator.pop(ctx);
                  _pickImageAndCreateNote(ImageSource.gallery);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickImageAndCreateNote(ImageSource source) async {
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
                generateBlurredThumbnail: false,
              );
      final noteImage = NoteImage(
        src: preparedImage.path,
        aspectRatio:
            '${preparedImage.dimensions.width}:${preparedImage.dimensions.height}',
        size: preparedImage.byteLength,
        lastModified: DateTime.now().toIso8601String(),
        index: 0,
      );

      // Create note with image
      final note = _createNewNote(
        content: json.encode([
          {'insert': '\n'},
        ]),
      );
      if (!mounted) return;
      final added = await commitAttachmentWithRetry(
        context: context,
        sourcePath: preparedImage.path,
        commit: () => note.addImage(noteImage),
        beforeFailurePrompt: () async => dismissProcessing(),
        beforeRetry: () async => showProcessing(),
        sourceLease: preparedImage.sourceLease,
      );
      if (!added) {
        dismissProcessing();
        return;
      }

      dismissProcessing();

      // Open the note in editor
      if (mounted) {
        openNote(context, note);
      }
    } catch (error, stackTrace) {
      AppLogger.error('Failed to prepare an image note', error, stackTrace);
      dismissProcessing();
      if (mounted) {
        snackbar(context.l10n.failedToCreateImageNote, Colors.red);
      }
    } finally {
      await preparedImage?.release();
      dismissProcessing();
    }
  }

  /// Create a new todo note with empty checkbox
  Future<void> _createTodoNote() async {
    // Create content with title and empty unchecked checkbox
    // Format: Title + header attribute, then newline with unchecked list attribute
    final contentJson = json.encode([
      {'insert': context.l10n.tasks},
      {
        'insert': '\n',
        'attributes': {'header': 1},
      },
      {
        'insert': '\n',
        'attributes': {'list': 'unchecked'},
      },
    ]);

    final note = _createNewNote(
      title: context.l10n.tasks,
      content: contentJson,
    );

    await note.save();

    if (mounted) {
      openNote(context, note, autoFocus: true, deleteIfUnchanged: true);
    }
  }
}
