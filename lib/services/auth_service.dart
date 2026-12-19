import 'browser_connection.dart'
    if (dart.library.js_interop) 'browser_connection_web.dart';

import 'auth_error_messages.dart';
import 'async_keyed_serializer.dart';
import 'remote_sync_cache_service.dart';
import 'local_storage_recovery.dart';
import 'sign_out_lock.dart'
    if (dart.library.js_interop) 'sign_out_lock_web.dart';

import 'google_sign_in_initialization.dart';

import 'package:better_keep/services/firebase_sync_preference.dart';
import 'package:better_keep/services/attachment_repair_coordinator.dart';
import 'package:better_keep/services/cloud_operation.dart';
import 'package:better_keep/services/cloud_read.dart';
import 'package:better_keep/services/cloud_session_recovery.dart';
import 'package:better_keep/services/e2ee/device_authorization.dart';

import 'dart:convert';
import 'dart:io';
import 'dart:async';

import 'package:crypto/crypto.dart';

import 'sketch_preview_repair_service.dart';

import 'package:better_keep/services/external_sync/external_sync_service.dart';

import 'package:alarm/alarm.dart';
import 'package:better_keep/components/user_avatar.dart';
import 'package:better_keep/config.dart';
import 'package:better_keep/models/app_progress.dart';
import 'package:better_keep/services/apple_auth.dart';
import 'package:better_keep/services/alarm_id_service.dart';
import 'package:better_keep/services/connected_provider_lifecycle.dart';
import 'package:better_keep/services/intent_handler_service.dart';
import 'package:better_keep/services/database.dart';
import 'package:better_keep/services/device_approval_notification_service.dart';
import 'package:better_keep/services/e2ee/e2ee_service.dart';
import 'package:better_keep/services/cloud_functions_helper.dart';
import 'package:better_keep/services/firebase_backend.dart';
import 'package:better_keep/services/firebase_apple_configuration.dart';
import 'package:better_keep/services/firebase_emulator_config.dart';
import 'package:better_keep/services/firebase_emulator_google_auth.dart';
import 'package:better_keep/services/firebase_scoped_preferences.dart';
import 'package:better_keep/services/label_sync_service.dart';
import 'package:better_keep/services/local_data_encryption.dart';
import 'package:better_keep/services/monetization/plan_service.dart';
import 'package:better_keep/services/note_share_service.dart';
import 'package:better_keep/services/note_sync_service.dart';
import 'package:better_keep/services/note_sort_service.dart';
import 'package:better_keep/services/oauth_transaction.dart';
import 'package:better_keep/services/post_sign_in_coordinator.dart';
import 'package:better_keep/services/recovered_oauth_sign_in_coordinator.dart';
import 'package:better_keep/services/reminder_session_service.dart';
import 'package:better_keep/services/reminder_sign_out_cleanup_service.dart';
import 'package:better_keep/services/review_access.dart';
import 'package:better_keep/services/e2ee/secure_storage.dart';
import 'package:better_keep/services/file_system.dart';
import 'package:better_keep/services/desktop_auth_service.dart';
import 'package:better_keep/state.dart';
import 'package:better_keep/utils/logger.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:better_keep/services/web_oauth_stub.dart'
    if (dart.library.html) 'package:better_keep/services/web_oauth.dart'
    as web_oauth;

enum SignOutStage { working, clearingDevice, finishing, retry }

enum SignOutProblem { secureStorage, database, otherWindow }

typedef _NativeAppleAuthorization = ({
  AuthorizationCredentialAppleID appleCredential,
  OAuthCredential firebaseCredential,
});

typedef _AppleSignInResult = ({
  UserCredential userCredential,
  AuthorizationCredentialAppleID? appleCredential,
});

typedef _OAuthCallbackResult = ({
  String transactionId,
  String? completionCode,
  bool linked,
});

typedef _PostSignInRequest = ({
  String uid,
  String provider,
  ValueChanged<AuthProgress>? onStatusChange,
});

class AuthService {
  static FirebaseAuth get _auth => FirebaseBackend.auth;
  static final GoogleSignIn _googleSignIn = GoogleSignIn.instance;

  /// Expose FirebaseAuth instance for email verification operations
  static FirebaseAuth get firebaseAuth => _auth;

  static final ValueNotifier<bool> isVerifying = ValueNotifier(false);
  static final ValueNotifier<PostSignInState> postSignInState = ValueNotifier(
    PostSignInState.idle,
  );

  // Completer for OAuth callback
  static Completer<_OAuthCallbackResult>? _oauthCompleter;
  static String? _pendingOAuthTransactionId;

  static Stream<User?> get userStream => _auth.userChanges();
  static User? get currentUser => _auth.currentUser;

  static Map<String, String>? _cachedProfile;
  static String? _localPhotoPath;
  static String? _localPhotoUid;

  // Cached Firestore linked providers (from custom OAuth flow)
  static Set<String> _firestoreLinkedProviders = {};

  // Cached primary provider (original sign-up method)
  static String? _primaryProvider;

  // Subscription for token revocation listener
  static StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>?
  _tokenRevocationSubscription;
  // Subscription for auth state changes
  static StreamSubscription<User?>? _authStateSubscription;
  // Cached token auth time to detect revocation
  static DateTime? _cachedTokenAuthTime;
  // Current user ID for revocation checks
  static _PostSignInRequest? _postSignInRequest;
  static Future<void>? _postSignInFuture;
  static int _postSignInGeneration = 0;
  static int _sessionEpoch = 0;
  static String? _observedUid;

  /// Captures identity transitions even when no Firebase account is loaded.
  static bool Function() captureSessionIdentity() {
    final epoch = _sessionEpoch;
    return () => epoch == _sessionEpoch;
  }

  static bool Function() captureSession() {
    final uid = currentUser?.uid;
    final epoch = _sessionEpoch;
    return () =>
        uid != null && currentUser?.uid == uid && epoch == _sessionEpoch;
  }

  // Flag to indicate session is invalid (user deleted/disabled)
  // When true, sync should be disabled and user should be warned to re-login
  static final ValueNotifier<bool> sessionInvalid = ValueNotifier(false);

  static String? _cachedUserId;
  static bool get hasDifferentLocalAccount =>
      _cachedUserId != null && currentUser?.uid != _cachedUserId;

  static bool get canRestoreLocalSession =>
      signOutStage.value == null &&
      _freshSignInUid == null &&
      currentUser != null &&
      currentUser!.uid == _cachedUserId &&
      !ReviewAccess.isReviewIdentity(currentUser!);

  static final CloudSessionRecovery cloudRecovery = CloudSessionRecovery(
    verify: (isCurrent) async {
      final user = currentUser;
      if (_deferLocalRestore) return CloudSessionState.pending;
      if (user == null ||
          hasDifferentLocalAccount ||
          sessionInvalid.value ||
          ReviewAccess.isReviewIdentity(user)) {
        return CloudSessionState.blocked;
      }
      try {
        final token = await user.getIdTokenResult(true);
        if (!isCurrent()) return CloudSessionState.pending;
        _cachedTokenAuthTime = token.authTime;
        final authorization = await E2EEService.instance
            .verifyLocalSessionAuthorization(isCurrent: isCurrent);
        if (!isCurrent()) return CloudSessionState.pending;
        return switch (authorization) {
          DeviceAuthorization.approved => CloudSessionState.ready,
          DeviceAuthorization.unavailable => CloudSessionState.unavailable,
          DeviceAuthorization.initializing ||
          DeviceAuthorization.unconfirmed ||
          DeviceAuthorization.pending => CloudSessionState.pending,
          _ => CloudSessionState.blocked,
        };
      } catch (error) {
        if (isCurrent() && _isDefinitiveIdentityFailure(error)) {
          sessionInvalid.value = true;
          _stopTokenRevocationListener();
          return CloudSessionState.blocked;
        }
        rethrow;
      }
    },
    onReady: (isCurrent) async {
      if (!isCurrent()) return;
      final user = currentUser!;
      _startTokenRevocationListener(user.uid);
      // Each service has its own initialization guard; wait for all outcomes so
      // partial startup is retried without launching overlapping restarts.
      final services = <Future<void> Function()>[
        () async {
          await NoteSyncService().init();
          if (isCurrent()) await NoteSyncService().refresh();
        },
        () async {
          await LabelSyncService().init();
          if (isCurrent()) await LabelSyncService().resumeCloudSync();
        },
        () => NoteSortService().startCloudSync(),
        refreshLinkedProviders,
        () => PlanService.instance.startSubscriptionListener(),
        () => DeviceApprovalNotificationService().init(),
        // Returning sessions update presence only; login owns account creation
        // and cancellation of scheduled deletion.
        () => FirebaseBackend.firestore
            .collection('users')
            .doc(user.uid)
            .update({'lastSeen': FieldValue.serverTimestamp()})
            .timeout(const Duration(seconds: 10)),
      ];
      await Future.wait(
        services.map((start) async {
          requireCurrentSession(isCurrent);
          await start();
        }),
      );
      if (isCurrent() &&
          canRestoreLocalSession &&
          E2EEService.instance.isCryptoReady &&
          postSignInState.value.hasRecoverableFailure &&
          postSignInState.value.stage ==
              PostSignInStage.encryptionInitialization) {
        postSignInState.value = PostSignInState.ready;
      }
    },
    onFailure: (error, stack) {
      AppLogger.error('[CLOUD_RECOVERY] Verification deferred', error, stack);
    },
  );

  static bool get canSyncCloud =>
      !hasDifferentLocalAccount &&
      !sessionInvalid.value &&
      cloudRecovery.state.value == CloudSessionState.ready;

  static bool _appForeground = true;
  static bool _observingConnection = false;

  static void setAppForeground(bool foreground) {
    _appForeground = foreground;
    ExternalSyncService.instance.setForeground(
      foreground && cloudRecovery.networkAvailable,
    );
    cloudRecovery.setForeground(foreground);
    if (foreground && canSyncCloud && AppState.get('db') != null) {
      final current = captureSession();
      unawaited(
        NoteSyncService().recheckReadyDependencies().catchError((
          Object error,
          StackTrace stack,
        ) {
          if (!current() || error is CloudOperationCancelled) return;
          if (isCloudConnectionFailure(error)) cloudRecovery.connectionLost();
          AppLogger.error(
            '[SYNC] Foreground dependency retry deferred',
            error,
            stack,
          );
        }),
      );
    }
  }

  static Map<String, String>? get cachedProfile => _cachedProfile;
  static String? get localPhotoPath =>
      (currentUser?.uid ?? _cachedUserId) == _localPhotoUid
      ? _localPhotoPath
      : null;

  /// Check if there's a pending OAuth request
  static bool get hasPendingOAuth =>
      _oauthCompleter != null && !_oauthCompleter!.isCompleted;

  /// Cancel any pending OAuth request
  static void cancelPendingOAuth() {
    if (_oauthCompleter != null && !_oauthCompleter!.isCompleted) {
      _oauthCompleter!.completeError(
        FirebaseAuthException(
          code: 'cancelled',
          message: 'Sign-in was cancelled',
        ),
      );
    }
    final transactionId = _pendingOAuthTransactionId;
    if (transactionId != null) {
      unawaited(removeOAuthTransaction(transactionId));
    }
    _oauthCompleter = null;
    _pendingOAuthTransactionId = null;
  }

  /// Handle OAuth callback from deep link
  /// Called when the app receives a browser OAuth completion deep link.
  /// or betterkeep://auth?linked=true&provider=xxx
  static Future<void> handleOAuthCallback(
    Uri uri, {
    required Future<void> appServicesReady,
  }) async {
    if (uri.scheme != 'betterkeep' || uri.host != 'auth') return;
    final transactionId = uri.queryParameters['transactionId'];
    if (transactionId == null) return;
    final transaction = await readOAuthTransaction(transactionId);
    if (transaction == null) return;
    if (_pendingOAuthTransactionId != null &&
        _pendingOAuthTransactionId != transactionId) {
      return;
    }

    // Check if cancelled
    if (uri.queryParameters['cancelled'] == 'true') {
      await removeOAuthTransaction(transactionId);
      if (_oauthCompleter != null && !_oauthCompleter!.isCompleted) {
        _oauthCompleter!.completeError(
          FirebaseAuthException(
            code: 'cancelled',
            message: 'Sign-in was cancelled',
          ),
        );
      }
      return;
    }

    // Check for error
    final error = uri.queryParameters['error'];
    if (error != null) {
      await removeOAuthTransaction(transactionId);
      if (_oauthCompleter != null && !_oauthCompleter!.isCompleted) {
        _oauthCompleter!.completeError(
          FirebaseAuthException(code: 'oauth-error', message: error),
        );
      }
      return;
    }

    // Check for successful link
    if (uri.queryParameters['linked'] == 'true') {
      await removeOAuthTransaction(transactionId);
      if (_oauthCompleter != null && !_oauthCompleter!.isCompleted) {
        _oauthCompleter!.complete((
          transactionId: transactionId,
          completionCode: null,
          linked: true,
        ));
      }
      return;
    }

    final completionCode = uri.queryParameters['code'];
    if (completionCode == null) return;
    final completer = _oauthCompleter;
    final coordinator = RecoveredOAuthSignInCoordinator<User>(
      redeemCompletion: (code, storedTransaction) => _redeemOAuthCompletion(
        completionCode: code,
        transaction: storedTransaction,
      ),
      authenticateWithCustomToken: (customToken) async {
        final credential = await _auth.signInWithCustomToken(customToken);
        return credential.user;
      },
      finalizeSignIn: (user, provider) => _completeSignIn(user, null, provider),
      removeTransaction: removeOAuthTransaction,
      setVerificationState: (value) => isVerifying.value = value,
      reportSecondaryFailure: (error, stackTrace) {
        unawaited(
          AppLogger.error(
            'OAuth recovery cleanup failed after a primary error',
            error,
            stackTrace,
          ),
        );
      },
    );

    await coordinator.completeCallback(
      transaction: transaction,
      completionCode: completionCode,
      appServicesReady: appServicesReady,
      completeInFlight: completer != null && !completer.isCompleted
          ? () {
              completer.complete((
                transactionId: transactionId,
                completionCode: completionCode,
                linked: false,
              ));
            }
          : null,
    );
  }

  static Future<String> _redeemOAuthCompletion({
    required String completionCode,
    required OAuthTransaction transaction,
  }) async {
    final result = await callCloudFunction('redeemOAuthCompletion', {
      'code': completionCode,
      'verifier': transaction.verifier,
    });
    final data = Map<String, dynamic>.from(result.data as Map);
    final customToken = data['customToken'];
    if (customToken is! String || customToken.isEmpty) {
      throw FirebaseAuthException(
        code: 'oauth-completion-invalid',
        message: 'The sign-in completion was invalid or expired.',
      );
    }
    return customToken;
  }

  /// Sign in using web OAuth flow
  /// On web: Opens popup window
  /// On mobile: Opens in-app browser and waits for deep link callback
  static Future<UserCredential> _signInWithWebOAuth({
    required String provider,
    ValueChanged<AuthProgress>? onStatusChange,
  }) async {
    onStatusChange?.call(AuthProgress.startingSignIn);
    final transaction = await createOAuthTransaction(
      provider: provider,
      mode: 'signin',
    );
    _pendingOAuthTransactionId = transaction.id;
    final authUrl = _buildCustomOAuthUrl(
      provider: provider,
      transaction: transaction,
    );

    try {
      late String completionCode;
      if (kIsWeb) {
        onStatusChange?.call(AuthProgress.waitingForSignIn);
        final result = await web_oauth.openOAuthPopup(
          authUrl.toString(),
          expectedTransactionId: transaction.id,
        );
        if (result.error != null && result.error!.isNotEmpty) {
          throw FirebaseAuthException(
            code: 'oauth-error',
            message: result.error!,
          );
        }
        if (result.cancelled || result.completionCode == null) {
          throw FirebaseAuthException(
            code: 'cancelled',
            message: 'Sign-in was cancelled or popup was blocked',
          );
        }
        completionCode = result.completionCode!;
      } else {
        _oauthCompleter = Completer<_OAuthCallbackResult>();
        if (!await launchUrl(
          authUrl,
          mode:
              provider == 'apple' &&
                  defaultTargetPlatform == TargetPlatform.windows
              ? LaunchMode.externalApplication
              : LaunchMode.inAppBrowserView,
        )) {
          throw FirebaseAuthException(
            code: 'launch-failed',
            message: 'Could not open authentication page',
          );
        }
        onStatusChange?.call(AuthProgress.waitingForSignIn);
        final callback = await _oauthCompleter!.future.timeout(
          const Duration(minutes: 5),
          onTimeout: () {
            throw FirebaseAuthException(
              code: 'timeout',
              message: 'Sign-in timed out. Please try again.',
            );
          },
        );
        if (callback.transactionId != transaction.id ||
            callback.completionCode == null) {
          throw FirebaseAuthException(
            code: 'oauth-completion-invalid',
            message: 'The sign-in completion did not match this request.',
          );
        }
        completionCode = callback.completionCode!;
      }

      onStatusChange?.call(AuthProgress.signingIn);
      final customToken = await _redeemOAuthCompletion(
        completionCode: completionCode,
        transaction: transaction,
      );
      return await _auth.signInWithCustomToken(customToken);
    } finally {
      await removeOAuthTransaction(transaction.id);
      _oauthCompleter = null;
      if (_pendingOAuthTransactionId == transaction.id) {
        _pendingOAuthTransactionId = null;
      }
    }
  }

  static Uri _buildCustomOAuthUrl({
    required String provider,
    required OAuthTransaction transaction,
    String mode = 'signin',
    String? linkToken,
  }) {
    return Uri.https(
      'betterkeep.app',
      provider == 'apple' ? '/oauth/apple' : '/oauth/start',
      {
        'provider': provider,
        'redirect': kIsWeb ? 'popup' : 'betterkeep',
        'mode': mode,
        'linkToken': ?linkToken,
        'flowVersion': '2',
        'completionChallenge': transaction.challenge,
        'clientTransactionId': transaction.id,
        if (kIsWeb) 'clientOrigin': web_oauth.currentOAuthClientOrigin(),
      },
    );
  }

  /// Initialize AuthService with optional pre-loaded SharedPreferences for faster startup.
  /// Token validation is deferred to background to not block app startup.
  static bool _deferLocalRestore = false;

  static Future<void> resetFreshIosInstall(
    SharedPreferences prefs, {
    required File installMarker,
    required Future<bool> Function() hasLocalLibrary,
    required Future<void> Function() clearIdentity,
    required Future<void> Function() signOut,
  }) async {
    var markerUncertain = false;
    try {
      if (await installMarker.readAsString() == 'complete') return;
      markerUncertain = true;
    } on PathNotFoundException {
      // A new install has no durable marker. Check upgrade evidence first.
    } on Exception {
      markerUncertain = true;
    }
    final existingAccount = FirebaseLocalDataScope.values.any(
      (scope) => ['user_uid', 'user_email'].any(
        (key) => prefs.getString(scope.preferenceKey(key))?.isNotEmpty == true,
      ),
    );
    if (prefs.getBool('has_launched_before') != true && !existingAccount) {
      bool? libraryPresent;
      try {
        libraryPresent = await hasLocalLibrary();
      } on Exception {
        // Failed filesystem/plugin probes cannot justify deleting an identity.
      }
      if (!markerUncertain && libraryPresent == false) await clearIdentity();
      if (libraryPresent != true) await signOut();
    }
    // This lives outside account cleanup. Commit it before allowing sign-in,
    // so a failed preferences write cannot wipe a newly approved identity.
    await installMarker.parent.create(recursive: true);
    final pending = File('${installMarker.path}.pending');
    await pending.writeAsString('complete', flush: true);
    await pending.rename(installMarker.path);
    try {
      await prefs.setBool('has_launched_before', true);
    } catch (error, stack) {
      AppLogger.error(
        'Could not update the legacy install preference',
        error,
        stack,
      );
    }
  }

  static Future<bool> _hasIosLocalLibrary() async {
    final databases = await getDatabasesPath();
    final support = await getApplicationSupportDirectory();
    for (final scope in FirebaseLocalDataScope.values) {
      final database = File(path.join(databases, scope.databaseName));
      try {
        // exists() can collapse access failures into absence; opening cannot.
        final handle = await database.open();
        await handle.close();
        return true;
      } on PathNotFoundException {
        // Continue checking the other scope and account media.
      }
      final directory = Directory(
        path.join(support.path, scope.fileDirectoryName),
      );
      try {
        await for (final entry in directory.list(followLinks: false)) {
          if (path.basename(entry.path).startsWith('bk-library-')) return true;
        }
      } on PathNotFoundException {
        // An absent scope directory is expected on first install.
      }
    }
    return false;
  }

  static Future<void> init({
    SharedPreferences? prefs,
    bool deferLocalRestore = false,
  }) async {
    _deferLocalRestore = deferLocalRestore;
    if (kIsWeb && !_observingConnection) {
      _observingConnection = true;
      observeBrowserConnection((available) {
        cloudRecovery.setNetworkAvailable(available);
        ExternalSyncService.instance.setForeground(_appForeground && available);
      });
    }
    try {
      await purgeExpiredOAuthTransactions();
    } catch (error, stackTrace) {
      AppLogger.error(
        'Failed to clear expired OAuth transactions',
        error,
        stackTrace,
      );
    }

    // Start GoogleSignIn initialization (doesn't need to complete before continuing)
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS || Platform.isMacOS)) {
      unawaited(
        initializeNativeGoogleSignIn().catchError((
          Object error,
          StackTrace stack,
        ) {
          AppLogger.error(
            'Google sign-in initialization deferred',
            error,
            stack,
          );
        }),
      );
    }

    // Use provided prefs or load fresh
    final prefsInstance = prefs ?? await SharedPreferences.getInstance();

    // iOS Keychain persists across app uninstalls/reinstalls, so Firebase Auth
    // may still have a valid session even after a fresh install.
    // SharedPreferences is cleared on uninstall, so we use it to detect a
    // fresh install and sign out to clear the stale Keychain token.
    if (!kIsWeb && Platform.isIOS) {
      await resetFreshIosInstall(
        prefsInstance,
        installMarker: File(
          path.join(
            (await getLibraryDirectory()).path,
            'BetterKeepInstallation',
            'identity-reset',
          ),
        ),
        hasLocalLibrary: _hasIosLocalLibrary,
        clearIdentity: E2EESecureStorage.instance.clearIosInstallIdentities,
        signOut: _auth.signOut,
      );
    }
    FirebaseSyncPreference.instance.init();
    final email = prefsInstance.getString(
      FirebaseScopedPreferences.key('user_email'),
    );
    final uid = prefsInstance.getString(
      FirebaseScopedPreferences.key('user_uid'),
    );

    _cachedUserId = uid;
    // Publish legacy paths only after the optional cache task verifies the file.
    _localPhotoUid = null;
    _localPhotoPath = null;
    if (email != null) {
      _cachedProfile = {
        'email': email,
        'displayName':
            prefsInstance.getString(
              FirebaseScopedPreferences.key('user_displayName'),
            ) ??
            '',
        'photoURL':
            prefsInstance.getString(
              FirebaseScopedPreferences.key('user_photoURL'),
            ) ??
            '',
      };

      // Download profile image in background (don't block startup)
      if (_cachedProfile!['photoURL']!.isNotEmpty) {
        unawaited(ensureProfileImageCached());
      }
    }

    // Start token revocation listener if user is already logged in
    final currentUser = _auth.currentUser;
    if (currentUser != null) {
      // Token refresh (even getIdTokenResult(false) after expiry) may require
      // a network. Local startup never waits for it.
      cloudRecovery.start(currentUser.uid);
    } else if (uid != null && email != null) {
      // We have cached user data but currentUser is null.
      // On all native platforms Firebase Auth may restore the session
      // asynchronously (e.g. from iOS Keychain / Android encrypted storage)
      // even after Firebase.initializeApp() resolves. Wait for a non-null
      // authStateChanges() emission before deciding the session is invalid.
      if (!kIsWeb) {
        final completer = Completer<User?>();
        late StreamSubscription<User?> tempSub;
        tempSub = _auth.authStateChanges().listen((user) {
          // Only complete on a non-null user. The stream typically emits
          // null immediately (meaning "no user yet"), which would resolve
          // the completer before Keychain restore has a chance to finish.
          // By ignoring null, we let the timeout handle the "no restore"
          // case while giving Firebase Auth the full window to restore.
          if (user != null && !completer.isCompleted) {
            completer.complete(user);
            tempSub.cancel();
          }
        });

        // Give Firebase Auth up to 5 seconds to restore the session.
        // On cold starts (especially iOS), Keychain restore can take longer
        // than expected. 2s was too aggressive and caused false session
        // invalidation.
        var restoredUser = await completer.future.timeout(
          const Duration(seconds: 5),
          onTimeout: () {
            tempSub.cancel();
            return null;
          },
        );

        // Retry: Firebase may have finished restoring just after timeout.
        // Check currentUser one more time before giving up.
        restoredUser ??= _auth.currentUser;

        if (restoredUser != null) {
          // Firebase Auth session was restored successfully.
          AppLogger.log(
            "Firebase Auth session restored for user: ${restoredUser.uid}",
          );
          cloudRecovery.start(restoredUser.uid);
        } else {
          // Authentication may still restore later.
          AppLogger.log(
            "Authentication restoration deferred; retaining cached profile",
          );
          AppLogger.log(
            "Cached user profile is waiting for Firebase authentication",
          );
          // Keep the auth stream active for a delayed local restore.
        }
      } else {
        // A delayed web auth restore is not a revoked session.
        AppLogger.log(
          "Waiting for authentication for cached profile (uid: $uid)",
        );
        AppLogger.log(
          "Cached user profile is waiting for Firebase authentication",
        );
        // A cached profile alone is not proof of a revoked identity.
      }
    }

    await ReminderSessionService.setSignedIn(
      _auth.currentUser != null,
      preferences: prefsInstance,
    );

    // Listen for auth state changes to start/stop the revocation listener
    _authStateSubscription?.cancel();
    _observedUid = _auth.currentUser?.uid;
    _authStateSubscription = _auth.authStateChanges().listen((user) async {
      if (user?.uid != _observedUid) {
        _observedUid = user?.uid;
        _sessionEpoch++;
        AttachmentRepairCoordinator.instance.reset();
        E2EEService.instance.resetInitialization();
        E2EEService.instance.deviceManager.invalidateSession();
        cloudRecovery.stop();
        _stopTokenRevocationListener();
      }
      final eventUid = user?.uid;
      await ReminderSessionService.setSignedIn(user != null);
      if (currentUser?.uid != eventUid) return;
      if (user != null && _tokenRevocationSubscription == null) {
        // If we're in the middle of sign-in, defer starting the listener
        // _completeSignIn will handle this after auth is fully complete
        if (isVerifying.value) {
          AppLogger.log(
            "Sign-in in progress, deferring token revocation listener",
          );
          return;
        }

        cloudRecovery.start(user.uid);
        if (!_deferLocalRestore &&
            canRestoreLocalSession &&
            _postSignInFuture == null &&
            E2EEService.instance.status.value == E2EEStatus.notInitialized) {
          unawaited(
            initializeCurrentUserServices().catchError((
              Object error,
              StackTrace stack,
            ) {
              AppLogger.error(
                'Deferred local session restoration failed',
                error,
                stack,
              );
            }),
          );
        }
      } else if (user == null) {
        _postSignInGeneration++;
        cloudRecovery.stop();
        // User logged out - stop the listener
        _stopTokenRevocationListener();
        _postSignInRequest = null;
        postSignInState.value = PostSignInState.idle;
        ReviewAccess.clear();
      }
    });
  }

  static final _profileImageFiles = AsyncKeyedSerializer<String>();
  static Future<void>? _profileImageTask;
  static (String, String, int)? _profileImageIdentity;

  /// Shared by startup and avatar widgets; optional network work never blocks
  /// account/encryption initialization, and simultaneous consumers reuse it.
  static Future<void> ensureProfileImageCached() {
    if (!FirebaseBackend.isConfigured) return Future.value();
    final user = currentUser;
    final url =
        user?.photoURL ??
        (user?.uid == _cachedUserId ? (_cachedProfile?['photoURL']) : null);
    if (kIsWeb ||
        user == null ||
        hasDifferentLocalAccount ||
        signOutStage.value != null ||
        url == null ||
        url.isEmpty) {
      return Future.value();
    }
    final identity = (user.uid, url, _sessionEpoch);
    if (_profileImageIdentity == identity && _profileImageTask != null) {
      return _profileImageTask!;
    }
    _profileImageIdentity = identity;
    final sessionCurrent = captureSession();
    bool current() => sessionCurrent() && _profileImageIdentity == identity;
    late final Future<void> task;
    task = _cacheProfileImage(url, user.uid, current, sessionCurrent)
        .whenComplete(() {
          if (identical(_profileImageTask, task)) _profileImageTask = null;
        });
    _profileImageTask = task;
    return task;
  }

  static Future<void> _cacheProfileImage(
    String url,
    String uid,
    bool Function() current,
    bool Function() sessionCurrent,
  ) async {
    HttpClient? client;
    try {
      if (!current()) return;
      final prefs = await AppState.prefs;
      final fs = await fileSystem();
      final generation = currentAccountFileGeneration(prefs);
      final scope = FirebaseScopedPreferences.scopeForPreferences(prefs);
      final previousUrl = prefs.getString(
        FirebaseScopedPreferences.key('user_photoURL_downloaded'),
      );
      final previousPath = prefs.getString(
        FirebaseScopedPreferences.key('user_local_photo'),
      );
      if (_cachedUserId == uid &&
          previousUrl == url &&
          previousPath != null &&
          await fs.exists(previousPath)) {
        if (current()) {
          _localPhotoUid = uid;
          _localPhotoPath = previousPath;
        }
        return;
      }
      // Keep each account's inventory identifiable even in a legacy shared root.
      final library = await fs.documentDir;
      final directory = path.join(library, 'profile_cache');
      final prefix = 'profile_${sha256.convert(utf8.encode(uid))}_';
      final filePath = path.join(
        directory,
        '$prefix${sha256.convert(utf8.encode(url))}.jpg',
      );
      final queueKey = '$directory/$prefix';
      Future<void> adopt() async {
        if (!current()) return;
        final alreadyCurrent = localPhotoPath == filePath;
        _localPhotoUid = uid;
        _localPhotoPath = filePath;
        if (alreadyCurrent) return;
        // Pruning and cache lookups share a queue, so a newer request cannot
        // adopt an older URL's file while its deletion is still in flight.
        try {
          final owned = RegExp('^${RegExp.escape(prefix)}[0-9a-f]{64}\\.jpg\$');
          for (final candidate in await fs.list(directory)) {
            if (!current()) return;
            if (candidate != filePath &&
                path.dirname(candidate) == directory &&
                owned.hasMatch(path.basename(candidate))) {
              await fs.delete(candidate);
            }
          }
        } catch (_) {
          // Optional cache housekeeping cannot turn a usable avatar into failure.
        }
      }

      final cached = await _profileImageFiles.run(queueKey, () async {
        if (!current()) return true;
        if (!await fs.exists(filePath)) return false;
        await adopt();
        return true;
      });
      if (cached) return;
      if (!current()) return;
      final http = client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 5);
      Future<Uint8List?> download() async {
        final request = await http.getUrl(Uri.parse(url));
        final response = await request.close();
        return response.statusCode == 200
            ? await consolidateHttpClientResponseBytes(response)
            : null;
      }

      final bytes = await download().timeout(const Duration(seconds: 5));
      client.close(force: true);
      client = null;
      if (bytes == null || !current()) return;
      await _profileImageFiles.run(queueKey, () async {
        if (!current()) return;
        try {
          await fs.writeBytes(filePath, bytes);
        } catch (_) {
          // A partial file must not become a cache hit on the next attempt.
          await fs.delete(filePath);
          rethrow;
        } finally {
          if (!sessionCurrent()) {
            await fs.delete(filePath);
            final active = currentAccountFileGeneration(prefs);
            final retiredLibrary =
                generation != null &&
                active != null &&
                active != generation &&
                FirebaseScopedPreferences.scopeForPreferences(prefs) == scope &&
                path.basename(library) == 'bk-library-$generation';
            for (final emptyParent in [
              directory,
              if (retiredLibrary) library,
            ]) {
              try {
                // Never recurse or delete a legacy support root. Nonempty
                // directories (including another late writer's files) survive.
                await Directory(emptyParent).delete();
              } on FileSystemException {
                // Best effort: account selection never relies on directory existence.
              }
            }
          }
        }
        await adopt();
      });
    } catch (error, stack) {
      if (current()) {
        AppLogger.error('Profile image download deferred', error, stack);
      }
    } finally {
      client?.close(force: true);
    }
  }

  static Future<UserCredential?> signInWithGoogle({
    ValueChanged<AuthProgress>? onStatusChange,
  }) async {
    try {
      isVerifying.value = true;

      // Ensure Firestore network is enabled (may have been left disabled after signout)
      await _ensureNetworkEnabled();

      // On web, check if E2EE storage is properly configured before using it
      final canUseE2EEStorage =
          !kIsWeb || E2EESecureStorage.isWebStorageConfigured;

      // Mark sign-in as in progress (for crash recovery)
      if (canUseE2EEStorage) {
        await E2EESecureStorage.instance.init();
        await E2EESecureStorage.instance.setSignInProgress(true);
      }

      UserCredential userCredential;

      if (FirebaseEmulatorConfig.isUsingEmulators &&
          FirebaseEmulatorConfig.googleAuthMode ==
              GoogleEmulatorAuthMode.mock) {
        onStatusChange?.call(AuthProgress.signingIn);
        AppLogger.log(
          '[Auth] Emulator mode: using deterministic google.com credential',
        );
        userCredential = await _auth.signInWithCredential(
          FirebaseEmulatorGoogleAuth.credential(),
        );
      } else if (kIsWeb) {
        // Web: Use signInWithPopup
        GoogleAuthProvider googleProvider = GoogleAuthProvider();
        googleProvider.addScope('email');
        userCredential = await _auth.signInWithPopup(googleProvider);
      } else if (Platform.isWindows || Platform.isLinux) {
        // Windows/Linux: Use custom loopback flow
        onStatusChange?.call(AuthProgress.startingSignIn);
        final tokens = await DesktopAuthService.signIn();

        onStatusChange?.call(AuthProgress.signingIn);
        final OAuthCredential credential = GoogleAuthProvider.credential(
          idToken: tokens['idToken'],
          accessToken: tokens['accessToken'],
        );

        userCredential = await _auth.signInWithCredential(credential);
      } else {
        // Android/iOS/macOS: Use native google_sign_in
        if (!_googleSignIn.supportsAuthenticate()) {
          throw Exception("Google Sign-In not supported on this platform.");
        }

        final GoogleSignInAccount googleUser = await _googleSignIn
            .authenticate();

        onStatusChange?.call(AuthProgress.signingIn);

        final GoogleSignInAuthentication googleAuth = googleUser.authentication;

        final OAuthCredential credential = GoogleAuthProvider.credential(
          idToken: googleAuth.idToken,
          accessToken: null,
        );

        userCredential = await _auth.signInWithCredential(credential);
      }

      if (userCredential.user != null) {
        await _completeSignIn(userCredential.user!, onStatusChange, 'google');
      }

      return userCredential;
    } catch (e, stackTrace) {
      AppLogger.error('Error signing in with Google', e, stackTrace);
      rethrow;
    } finally {
      isVerifying.value = false;
    }
  }

  /// Sign in with Apple
  static Future<UserCredential?> signInWithApple({
    ValueChanged<AuthProgress>? onStatusChange,
  }) async {
    var failureStage = 'preparation';
    try {
      isVerifying.value = true;
      await _ensureNetworkEnabled();

      final canUseE2EEStorage =
          !kIsWeb || E2EESecureStorage.isWebStorageConfigured;
      if (canUseE2EEStorage) {
        await E2EESecureStorage.instance.init();
        await E2EESecureStorage.instance.setSignInProgress(true);
      }

      onStatusChange?.call(AuthProgress.signingIn);

      final result = await runAppleAuthFlow<_AppleSignInResult>(
        flow: appleAuthFlowFor(isWeb: kIsWeb, platform: defaultTargetPlatform),
        webPopup: () async {
          failureStage = 'firebase-provider';
          onStatusChange?.call(AuthProgress.signingIn);
          return (
            userCredential: await _auth.signInWithPopup(
              buildAppleAuthProvider(),
            ),
            appleCredential: null,
          );
        },
        firebaseProvider: () async {
          failureStage = 'firebase-provider';
          onStatusChange?.call(AuthProgress.signingIn);
          return (
            userCredential: await runAppleProviderSignIn(
              platform: defaultTargetPlatform,
              browserSignIn: () {
                failureStage = 'browser-oauth';
                return _signInWithWebOAuth(
                  provider: 'apple',
                  onStatusChange: onStatusChange,
                );
              },
              firebaseSignIn: () =>
                  _auth.signInWithProvider(buildAppleAuthProvider()),
            ),
            appleCredential: null,
          );
        },
        nativeCredential: () async {
          failureStage = 'apple-authorization';
          final authorization = await _requestNativeAppleAuthorization();
          failureStage = 'firebase-credential-exchange';
          onStatusChange?.call(AuthProgress.signingIn);
          return (
            userCredential: await _auth.signInWithCredential(
              authorization.firebaseCredential,
            ),
            appleCredential: authorization.appleCredential,
          );
        },
      );

      final userCredential = result.userCredential;
      final appleCredential = result.appleCredential;

      // Apple only returns the name on first sign-in, so update the profile
      if (userCredential.user != null &&
          (appleCredential?.givenName != null ||
              appleCredential?.familyName != null)) {
        final displayName =
            '${appleCredential?.givenName ?? ''} ${appleCredential?.familyName ?? ''}'
                .trim();
        if (displayName.isNotEmpty) {
          await userCredential.user!.updateDisplayName(displayName);
        }
      }

      if (userCredential.user != null) {
        failureStage = 'post-login-initialization';
        await _completeSignIn(userCredential.user!, onStatusChange, 'apple');
      }

      return userCredential;
    } catch (e, stackTrace) {
      final diagnosticContext = await activeAppleFirebaseDiagnosticContext();
      await AppLogger.error(
        'Error signing in with Apple at $failureStage ($diagnosticContext)',
        e,
        stackTrace,
      );
      rethrow;
    } finally {
      isVerifying.value = false;
    }
  }

  static Future<_NativeAppleAuthorization>
  _requestNativeAppleAuthorization() async {
    final nonce = AppleNonce.generate();
    final appleCredential = await SignInWithApple.getAppleIDCredential(
      scopes: [
        AppleIDAuthorizationScopes.email,
        AppleIDAuthorizationScopes.fullName,
      ],
      nonce: nonce.hashed,
    );

    return (
      appleCredential: appleCredential,
      firebaseCredential: buildNativeAppleFirebaseCredential(
        appleCredential: appleCredential,
        rawNonce: nonce.raw,
      ),
    );
  }

  /// Sign in with Facebook
  static Future<UserCredential?> signInWithFacebook({
    ValueChanged<AuthProgress>? onStatusChange,
  }) async {
    try {
      isVerifying.value = true;
      await _ensureNetworkEnabled();

      final canUseE2EEStorage =
          !kIsWeb || E2EESecureStorage.isWebStorageConfigured;
      if (canUseE2EEStorage) {
        await E2EESecureStorage.instance.init();
        await E2EESecureStorage.instance.setSignInProgress(true);
      }

      UserCredential userCredential;

      // Use custom OAuth flow for all platforms (consistent experience)
      userCredential = await _signInWithWebOAuth(
        provider: 'facebook',
        onStatusChange: onStatusChange,
      );

      if (userCredential.user != null) {
        await _completeSignIn(userCredential.user!, onStatusChange, 'facebook');
      }

      return userCredential;
    } catch (e, stackTrace) {
      AppLogger.error('Error signing in with Facebook', e, stackTrace);
      rethrow;
    } finally {
      isVerifying.value = false;
    }
  }

  /// Sign in with GitHub
  static Future<UserCredential?> signInWithGitHub({
    ValueChanged<AuthProgress>? onStatusChange,
  }) async {
    try {
      isVerifying.value = true;
      await _ensureNetworkEnabled();

      final canUseE2EEStorage =
          !kIsWeb || E2EESecureStorage.isWebStorageConfigured;
      if (canUseE2EEStorage) {
        await E2EESecureStorage.instance.init();
        await E2EESecureStorage.instance.setSignInProgress(true);
      }

      UserCredential userCredential;

      // Use custom OAuth flow for all platforms (consistent experience)
      userCredential = await _signInWithWebOAuth(
        provider: 'github',
        onStatusChange: onStatusChange,
      );

      if (userCredential.user != null) {
        await _completeSignIn(userCredential.user!, onStatusChange, 'github');
      }

      return userCredential;
    } catch (e, stackTrace) {
      AppLogger.error('Error signing in with GitHub', e, stackTrace);
      rethrow;
    } finally {
      isVerifying.value = false;
    }
  }

  /// Sign in with Twitter/X
  static Future<UserCredential?> signInWithTwitter({
    ValueChanged<AuthProgress>? onStatusChange,
  }) async {
    try {
      isVerifying.value = true;
      await _ensureNetworkEnabled();

      final canUseE2EEStorage =
          !kIsWeb || E2EESecureStorage.isWebStorageConfigured;
      if (canUseE2EEStorage) {
        await E2EESecureStorage.instance.init();
        await E2EESecureStorage.instance.setSignInProgress(true);
      }

      UserCredential userCredential;

      // Use custom OAuth flow for all platforms (consistent experience)
      userCredential = await _signInWithWebOAuth(
        provider: 'twitter',
        onStatusChange: onStatusChange,
      );

      if (userCredential.user != null) {
        await _completeSignIn(userCredential.user!, onStatusChange, 'twitter');
      }

      return userCredential;
    } catch (e, stackTrace) {
      AppLogger.error('Error signing in with Twitter', e, stackTrace);
      rethrow;
    } finally {
      isVerifying.value = false;
    }
  }

  /// Sign up with email and password
  /// User will be kept signed in but shown email verification page until verified
  static Future<UserCredential?> signUpWithEmail({
    required String email,
    required String password,
    ValueChanged<AuthProgress>? onStatusChange,
  }) async {
    try {
      isVerifying.value = true;
      await _ensureNetworkEnabled();

      final canUseE2EEStorage =
          !kIsWeb || E2EESecureStorage.isWebStorageConfigured;
      if (canUseE2EEStorage) {
        await E2EESecureStorage.instance.init();
        await E2EESecureStorage.instance.setSignInProgress(true);
      }

      onStatusChange?.call(AuthProgress.creatingAccount);
      final userCredential = await _auth.createUserWithEmailAndPassword(
        email: email,
        password: password,
      );

      if (userCredential.user != null) {
        // Keep user signed in - app.dart will show EmailVerificationPage
        // which will send OTP for verification
        if (canUseE2EEStorage) {
          await E2EESecureStorage.instance.setSignInProgress(false);
        }
        onStatusChange?.call(AuthProgress.verifying);
      }

      return userCredential;
    } catch (e, stackTrace) {
      AppLogger.error('Error signing up with email', e, stackTrace);
      rethrow;
    } finally {
      isVerifying.value = false;
    }
  }

  /// Sign in with email and password
  /// If email is not verified, user stays signed in but app.dart shows verification page
  static Future<UserCredential?> signInWithEmail({
    required String email,
    required String password,
    ValueChanged<AuthProgress>? onStatusChange,
  }) async {
    try {
      isVerifying.value = true;
      onStatusChange?.call(AuthProgress.verifying);

      // Ensure Firestore network is enabled (may have been left disabled after signout)
      await _ensureNetworkEnabled();

      // On web, check if E2EE storage is properly configured before using it
      final canUseE2EEStorage =
          !kIsWeb || E2EESecureStorage.isWebStorageConfigured;

      if (canUseE2EEStorage) {
        await E2EESecureStorage.instance.init();
        onStatusChange?.call(AuthProgress.startingSignIn);
        await E2EESecureStorage.instance.setSignInProgress(true);
      } else {
        onStatusChange?.call(AuthProgress.startingSignIn);
      }

      onStatusChange?.call(AuthProgress.signingIn);
      final userCredential = await _auth.signInWithEmailAndPassword(
        email: email,
        password: password,
      );

      if (userCredential.user != null) {
        // Reload user to get the latest emailVerified status
        await userCredential.user!.reload();
        final user = _auth.currentUser;

        if (user != null && !user.emailVerified) {
          // Email not verified - keep user signed in
          // app.dart will show EmailVerificationPage
          onStatusChange?.call(AuthProgress.verifying);
          if (canUseE2EEStorage) {
            await E2EESecureStorage.instance.setSignInProgress(false);
          }
          // Return the credential - app.dart will handle showing verification page
          return userCredential;
        }

        await _completeSignIn(userCredential.user!, onStatusChange, 'email');
      }

      return userCredential;
    } catch (e, stackTrace) {
      AppLogger.error('Error signing in with email', e, stackTrace);
      rethrow;
    } finally {
      isVerifying.value = false;
    }
  }

  /// Send password reset email (legacy - keeping for backwards compatibility)
  static Future<void> sendPasswordResetEmail(String email) async {
    await _auth.sendPasswordResetEmail(email: email);
  }

  // ============================================================
  // PASSWORD RESET OTP
  // ============================================================

  /// Send OTP for password reset
  /// Returns a map with 'success', 'message', and 'maskedEmail'
  static Future<Map<String, dynamic>> sendPasswordResetOtp(String email) async {
    final result = await callCloudFunction('sendPasswordResetOtp', {
      'email': email,
    });
    return Map<String, dynamic>.from(result.data as Map);
  }

  /// Reset password with OTP verification
  /// Returns a map with 'success' and 'message'
  static Future<Map<String, dynamic>> resetPasswordWithOtp({
    required String email,
    required String otp,
    required String newPassword,
  }) async {
    final result = await callCloudFunction('resetPasswordWithOtp', {
      'email': email,
      'otp': otp,
      'newPassword': newPassword,
    });
    return Map<String, dynamic>.from(result.data as Map);
  }

  /// Verify password reset OTP (without resetting password)
  /// Returns a map with 'success' and 'message'
  static Future<Map<String, dynamic>> verifyPasswordResetOtp({
    required String email,
    required String otp,
  }) async {
    final result = await callCloudFunction('verifyPasswordResetOtp', {
      'email': email,
      'otp': otp,
    });
    return Map<String, dynamic>.from(result.data as Map);
  }

  // ============================================================
  // EMAIL VERIFICATION OTP
  // ============================================================

  /// Send OTP for email verification
  /// Returns a map with 'success', 'email' (masked), and 'expiresIn'
  static Future<Map<String, dynamic>> sendEmailVerificationOtp() async {
    final result = await callCloudFunction('sendEmailVerificationOtp');
    return Map<String, dynamic>.from(result.data as Map);
  }

  /// Verify email with OTP
  /// Returns a map with 'success' and 'message'
  static Future<Map<String, dynamic>> verifyEmailVerificationOtp(
    String otp,
  ) async {
    final result = await callCloudFunction('verifyEmailVerificationOtp', {
      'otp': otp,
    });
    return Map<String, dynamic>.from(result.data as Map);
  }

  // ============================================================
  // ACCOUNT LINKING - Connect multiple sign-in providers
  // ============================================================

  /// Get list of linked provider IDs for current user
  /// Returns providers that are connected (primary + linked)
  static List<String> getLinkedProviderIds() {
    final user = currentUser;
    if (user == null) return [];

    final providers = <String>{};

    // 1. Firebase Auth providers (for native SDK sign-ins)
    providers.addAll(user.providerData.map((info) => info.providerId));

    // 2. Firestore linked providers (from custom OAuth flow)
    providers.addAll(_firestoreLinkedProviders);

    // 3. Primary provider (original sign-up method)
    final primaryId = getPrimaryProviderId();
    if (primaryId != null) {
      providers.add(primaryId);
    }

    return providers.toList();
  }

  /// Refresh the Firestore linked providers cache from the user document
  static Future<void> refreshLinkedProviders() async {
    final user = currentUser;
    if (user == null) {
      _firestoreLinkedProviders = {};
      _primaryProvider = null;
      return;
    }

    final isCurrent = captureSession();
    try {
      final userDoc = await FirebaseBackend.firestore
          .collection('users')
          .doc(user.uid)
          .get(const GetOptions(source: Source.server))
          .timeout(const Duration(seconds: 10));
      if (!isCurrent()) return;
      _cacheLinkedProviders(userDoc);
    } catch (e) {
      if (!isCurrent()) return;
      if (isCloudConnectionFailure(e)) cloudRecovery.connectionLost();
      AppLogger.error('Failed to refresh linked providers: $e');
    }
  }

  /// Presence writes can appear in server reads before acknowledgement. Keep
  /// the previous metadata until this read or the user listener is authoritative.
  static void _cacheLinkedProviders(
    DocumentSnapshot<Map<String, dynamic>> snapshot,
  ) {
    if (!snapshot.exists ||
        snapshot.metadata.isFromCache ||
        snapshot.metadata.hasPendingWrites) {
      return;
    }
    try {
      final data = snapshot.data();
      final linkedProviders = data?['linkedProviders'] as Map<String, dynamic>?;
      final primaryProvider = data?['provider'] as String?;
      final providers = linkedProviders?.keys
          .map((key) => key.contains('.') ? key : '$key.com')
          .toSet();
      _firestoreLinkedProviders = providers ?? {};
      _primaryProvider = primaryProvider;
    } catch (error) {
      // Malformed profile metadata must not interrupt revocation handling.
      AppLogger.error('Failed to parse linked providers: $error');
    }
  }

  /// Get the primary provider ID (original sign-up method)
  /// Returns provider in format like 'google.com', 'facebook.com', etc.
  static String? getPrimaryProviderId() {
    // If we have a cached primary provider, convert and return it
    if (_primaryProvider != null) {
      // Convert stored provider name to Firebase provider ID format
      switch (_primaryProvider) {
        case 'google':
          return 'google.com';
        case 'facebook':
          return 'facebook.com';
        case 'github':
          return 'github.com';
        case 'twitter':
          return 'twitter.com';
        case 'email':
          return 'password';
        default:
          return _primaryProvider!.contains('.')
              ? _primaryProvider
              : '$_primaryProvider.com';
      }
    }

    // Fallback: Check Firebase Auth's providerData
    final user = currentUser;
    if (user != null && user.providerData.isNotEmpty) {
      return user.providerData.first.providerId;
    }

    // Last resort: If we have any Firestore linked providers, don't return null
    // The primary should be determined by Firestore 'provider' field
    // If that's missing, we need to fetch it
    return null;
  }

  /// Add a provider to the local cache (called after successful OAuth linking)
  static void addLinkedProvider(String providerId) {
    _firestoreLinkedProviders.add(providerId);
  }

  /// Check if a specific provider is linked
  static bool isProviderLinked(String providerId) {
    return getLinkedProviderIds().contains(providerId);
  }

  /// Link Google account to current user
  /// Security: Requires user to authenticate with Google, proving ownership
  static Future<void> linkWithGoogle({required String linkToken}) async {
    final user = currentUser;
    if (user == null) throw Exception('No user signed in');
    ReviewAccess.ensureCloudMutationAllowed(
      user,
      operation: 'Connected accounts',
    );

    try {
      if (FirebaseEmulatorConfig.isUsingEmulators &&
          FirebaseEmulatorConfig.googleAuthMode ==
              GoogleEmulatorAuthMode.mock) {
        await user.linkWithCredential(FirebaseEmulatorGoogleAuth.credential());
      } else if (kIsWeb) {
        GoogleAuthProvider googleProvider = GoogleAuthProvider();
        googleProvider.addScope('email');
        await user.linkWithPopup(googleProvider);
      } else if (Platform.isWindows || Platform.isLinux) {
        final tokens = await DesktopAuthService.signIn();
        final OAuthCredential credential = GoogleAuthProvider.credential(
          idToken: tokens['idToken'],
          accessToken: tokens['accessToken'],
        );
        await user.linkWithCredential(credential);
      } else {
        if (!_googleSignIn.supportsAuthenticate()) {
          throw Exception("Google Sign-In not supported on this platform.");
        }
        final GoogleSignInAccount googleUser = await _googleSignIn
            .authenticate();
        final GoogleSignInAuthentication googleAuth = googleUser.authentication;
        final OAuthCredential credential = GoogleAuthProvider.credential(
          idToken: googleAuth.idToken,
          accessToken: null,
        );
        await user.linkWithCredential(credential);
      }
      await _confirmNativeAccountLink(
        provider: 'google.com',
        linkToken: linkToken,
      );
      AppLogger.log('Successfully linked Google account');
    } catch (e, stackTrace) {
      AppLogger.error('Error linking Google account', e, stackTrace);
      rethrow;
    }
  }

  /// Link Facebook account to current user using OAuth flow
  /// Security: User must authenticate with Facebook, proving ownership
  static Future<void> linkWithFacebook({required String linkToken}) async {
    await _linkWithWebOAuth(provider: 'facebook', linkToken: linkToken);
  }

  /// Link GitHub account to current user using OAuth flow
  /// Security: User must authenticate with GitHub, proving ownership
  static Future<void> linkWithGitHub({required String linkToken}) async {
    await _linkWithWebOAuth(provider: 'github', linkToken: linkToken);
  }

  /// Link Twitter/X account to current user using OAuth flow
  /// Security: User must authenticate with Twitter, proving ownership
  static Future<void> linkWithTwitter({required String linkToken}) async {
    await _linkWithWebOAuth(provider: 'twitter', linkToken: linkToken);
  }

  /// Link Apple account to current user
  /// Security: User must authenticate with Apple, proving ownership
  static Future<void> linkWithApple({required String linkToken}) async {
    final user = currentUser;
    if (user == null) throw Exception('No user signed in');
    ReviewAccess.ensureCloudMutationAllowed(
      user,
      operation: 'Connected accounts',
    );

    try {
      await runAppleAuthFlow<void>(
        flow: appleAuthFlowFor(isWeb: kIsWeb, platform: defaultTargetPlatform),
        webPopup: () async {
          await user.linkWithPopup(buildAppleAuthProvider());
        },
        firebaseProvider: () async {
          await user.linkWithProvider(buildAppleAuthProvider());
        },
        nativeCredential: () async {
          final authorization = await _requestNativeAppleAuthorization();
          await user.linkWithCredential(authorization.firebaseCredential);
        },
      );

      await _confirmNativeAccountLink(
        provider: 'apple.com',
        linkToken: linkToken,
      );
      AppLogger.log('Successfully linked Apple account');
    } catch (e, stackTrace) {
      AppLogger.error('Error linking Apple account', e, stackTrace);
      rethrow;
    }
  }

  /// Internal method to link account using custom OAuth flow
  static Future<void> _linkWithWebOAuth({
    required String provider,
    required String linkToken,
  }) async {
    final user = currentUser;
    if (user == null) throw Exception('No user signed in');
    ReviewAccess.ensureCloudMutationAllowed(
      user,
      operation: 'Connected accounts',
    );

    AppLogger.log('Starting $provider OAuth link flow for user ${user.uid}');
    final transaction = await createOAuthTransaction(
      provider: provider,
      mode: 'link',
    );
    _pendingOAuthTransactionId = transaction.id;
    final authUrl = _buildCustomOAuthUrl(
      provider: provider,
      transaction: transaction,
      mode: 'link',
      linkToken: linkToken,
    );

    try {
      if (kIsWeb) {
        final result = await web_oauth.openOAuthPopup(
          authUrl.toString(),
          expectedTransactionId: transaction.id,
        );
        if (result.error != null && result.error!.isNotEmpty) {
          throw FirebaseAuthException(
            code: 'oauth-error',
            message: result.error!,
          );
        }
        if (result.cancelled || !result.linked) {
          throw FirebaseAuthException(
            code: 'cancelled',
            message: 'Account linking was cancelled',
          );
        }
      } else {
        _oauthCompleter = Completer<_OAuthCallbackResult>();
        if (!await launchUrl(authUrl, mode: LaunchMode.inAppBrowserView)) {
          throw FirebaseAuthException(
            code: 'launch-failed',
            message: 'Could not open authentication page',
          );
        }
        final callback = await _oauthCompleter!.future.timeout(
          const Duration(minutes: 5),
          onTimeout: () {
            throw FirebaseAuthException(
              code: 'timeout',
              message: 'Linking timed out. Please try again.',
            );
          },
        );
        if (callback.transactionId != transaction.id || !callback.linked) {
          throw FirebaseAuthException(
            code: 'oauth-completion-invalid',
            message: 'The account-link completion did not match this request.',
          );
        }
      }

      addLinkedProvider('$provider.com');
      AppLogger.log('Successfully linked $provider account via OAuth');
    } finally {
      await removeOAuthTransaction(transaction.id);
      _oauthCompleter = null;
      if (_pendingOAuthTransactionId == transaction.id) {
        _pendingOAuthTransactionId = null;
      }
    }
  }

  static Future<void> _confirmNativeAccountLink({
    required String provider,
    required String linkToken,
  }) async {
    await callCloudFunction('confirmAccountLink', {
      'provider': provider,
      'linkToken': linkToken,
    });
    addLinkedProvider(provider);
  }

  /// Unlink a provider from current user
  /// Removes the provider from Firebase Auth and Firestore metadata.
  static Future<void> unlinkProvider(String providerId) async {
    final user = currentUser;
    if (user == null) throw Exception('No user signed in');
    ReviewAccess.ensureCloudMutationAllowed(
      user,
      operation: 'Connected accounts',
    );

    // Convert provider ID to Firestore key format
    String firestoreKey;
    switch (providerId) {
      case 'google.com':
        firestoreKey = 'google';
        break;
      case 'facebook.com':
        firestoreKey = 'facebook';
        break;
      case 'github.com':
        firestoreKey = 'github';
        break;
      case 'twitter.com':
        firestoreKey = 'twitter';
        break;
      default:
        firestoreKey = providerId.replaceAll('.com', '');
    }

    try {
      final firestore = FirebaseBackend.firestore;
      await unlinkConnectedProvider(
        providerId: providerId,
        firebaseProviderIds: user.providerData.map((info) => info.providerId),
        removeMetadata: () async {
          await firestore.collection('users').doc(user.uid).update({
            'linkedProviders.$firestoreKey': FieldValue.delete(),
          });
        },
        clearCachedProvider: () {
          _firestoreLinkedProviders.remove(providerId);
        },
        unlinkFirebaseProvider: (linkedProviderId) async {
          await user.unlink(linkedProviderId);
        },
      );

      AppLogger.log('Successfully unlinked provider: $providerId');
    } catch (e, stackTrace) {
      AppLogger.error('Error unlinking provider: $providerId', e, stackTrace);
      rethrow;
    }
  }

  /// Sets Pro claims in emulator mode for testing.
  /// In emulator mode, the beforeUserSignedIn blocking function doesn't trigger,
  /// so we need to manually set Pro claims via a Cloud Function.
  static Future<void> _setEmulatorProClaims(
    User user,
    ValueChanged<AuthProgress>? onStatusChange,
  ) async {
    if (!FirebaseEmulatorConfig.isUsingEmulators) return;

    AppLogger.log("[SIGN_IN] Emulator mode detected, setting Pro claims...");
    onStatusChange?.call(AuthProgress.checkingAccount);

    try {
      AppLogger.log("[SIGN_IN] Calling setEmulatorTestClaims function...");
      final result = await callCloudFunction('setEmulatorTestClaims');
      AppLogger.log("[SIGN_IN] setEmulatorTestClaims result: ${result.data}");

      // Wait for claims to propagate in the emulator
      await Future.delayed(const Duration(milliseconds: 500));

      // Force token refresh to get the new claims
      await user.getIdToken(true);

      // Verify claims were set
      final tokenResult = await user.getIdTokenResult(true);
      final plan = tokenResult.claims?['plan'];
      AppLogger.log("[SIGN_IN] Token claims after refresh: plan=$plan");

      if (plan != 'pro') {
        // Try one more time after a longer delay
        AppLogger.log("[SIGN_IN] Claims not propagated, waiting longer...");
        await Future.delayed(const Duration(seconds: 1));
        await user.getIdToken(true);
      }
    } catch (e, stackTrace) {
      AppLogger.error(
        "[SIGN_IN] Failed to set emulator test claims",
        e,
        stackTrace,
      );
    }
  }

  /// Common sign-in completion logic
  static Future<void> _completeSignIn(
    User user,
    ValueChanged<AuthProgress>? onStatusChange,
    String provider,
  ) async {
    await _signOutFuture;
    final prefs = await AppState.prefs;
    if (kIsWeb) await FirebaseScopedPreferences.reload(prefs);
    if (signOutStage.value != null ||
        LocalStorageRecovery(prefs).signOutPending) {
      throw StateError('Local sign-out has not finished');
    }
    if (currentUser?.uid != user.uid) return;
    _deferLocalRestore = false;
    _freshSignInUid = user.uid;
    return _startPostSignInInitialization(
      user: user,
      provider: provider,
      onStatusChange: onStatusChange,
    );
  }

  static String? _freshSignInUid;

  // Explicit sign-in must not inherit stale cursors, including after partial
  // storage loss. Restored sessions do not enter this path.
  static Future<void> _resetSyncForLogin() async {
    cloudRecovery.stop();
    await NoteSyncService().dispose();
    await LabelSyncService().dispose();
    await AppState.clearSyncCheckpoints();
    await RemoteSyncCacheService().clear(strict: true);
  }

  /// Initializes cloud and encryption services for a restored Firebase Auth
  /// session. This uses the same recoverable pipeline as a fresh sign-in.
  static Future<void> initializeCurrentUserServices() async {
    final prefs = await AppState.prefs;
    if (kIsWeb) await FirebaseScopedPreferences.reload(prefs);
    if (signOutStage.value != null ||
        LocalStorageRecovery(prefs).signOutPending) {
      return;
    }
    _deferLocalRestore = false;
    final user = currentUser;
    final current = captureSession();
    if (user == null) {
      postSignInState.value = PostSignInState.idle;
      return;
    }

    if (canRestoreLocalSession &&
        await E2EEService.instance.preloadCachedStatus()) {
      if (!current()) return;
      postSignInState.value = PostSignInState.ready;
      // Local startup and Firebase recovery must not wait for another provider's
      // session initialization or for retired provider work to drain.
      unawaited(ExternalSyncService.instance.resume());
      cloudRecovery.start(user.uid);
      unawaited(cloudRecovery.check());
      return;
    }

    if (!current()) return;
    if (canRestoreLocalSession) {
      final local = E2EEService.instance.localState;
      final requiresLocalRepair =
          local == LocalEncryptionState.unavailable ||
          local == LocalEncryptionState.legacyRecoveryUnavailable ||
          local == LocalEncryptionState.corrupt;
      if (requiresLocalRepair ||
          local == LocalEncryptionState.pending ||
          local == LocalEncryptionState.revoked ||
          local == LocalEncryptionState.needsRecovery) {
        postSignInState.value = PostSignInState.recoverableFailure(
          PostSignInStage.encryptionInitialization,
          operation: 'restore-local-encryption',
        );
        if (!requiresLocalRepair) {
          cloudRecovery.start(user.uid);
          unawaited(cloudRecovery.check());
        }
        return;
      }
    }
    await _startPostSignInInitialization(
      user: user,
      provider: _providerNameFor(user),
    );
  }

  /// Retries the complete authenticated startup sequence after a transient
  /// identity, account, or encryption failure.
  static Future<void> retryPostSignInInitialization() async {
    final current = captureSession();
    if (canRestoreLocalSession &&
        await E2EEService.instance.preloadCachedStatus()) {
      if (!current()) return;
      postSignInState.value = PostSignInState.ready;
      unawaited(ExternalSyncService.instance.resume());
      cloudRecovery.start(currentUser!.uid);
      unawaited(cloudRecovery.check());
      return;
    }
    if (!current()) return;
    if (canRestoreLocalSession &&
        E2EEService.instance.localState ==
            LocalEncryptionState.legacyRecoveryUnavailable) {
      // Preload already retried the legacy key locally. A network request
      // cannot unlock it and could hide the recovery guidance when offline.
      return;
    }
    final inFlight = _postSignInFuture;
    if (inFlight != null) {
      await inFlight;
      if (!postSignInState.value.hasRecoverableFailure &&
          E2EEService.instance.status.value != E2EEStatus.error) {
        return;
      }
    }

    final user = currentUser;
    if (user == null) {
      postSignInState.value = PostSignInState.idle;
      return;
    }

    if (E2EEService.instance.status.value == E2EEStatus.error) {
      E2EEService.instance.status.value = E2EEStatus.notInitialized;
      E2EEService.instance.resetInitialization();
    }

    final previousRequest = _postSignInRequest;
    await _startPostSignInInitialization(
      user: user,
      provider: previousRequest != null && previousRequest.uid == user.uid
          ? previousRequest.provider
          : _providerNameFor(user),
      onStatusChange: previousRequest != null && previousRequest.uid == user.uid
          ? previousRequest.onStatusChange
          : null,
    );
  }

  static Future<void> _startPostSignInInitialization({
    required User user,
    required String provider,
    ValueChanged<AuthProgress>? onStatusChange,
  }) {
    final running = _postSignInFuture;
    if (running != null) return running;

    final request = (
      uid: user.uid,
      provider: provider,
      onStatusChange: onStatusChange,
    );
    _postSignInRequest = request;

    late final Future<void> initialization;
    initialization = _runPostSignInInitialization(request).whenComplete(() {
      if (identical(_postSignInFuture, initialization)) {
        _postSignInFuture = null;
      }
    });
    _postSignInFuture = initialization;
    return initialization;
  }

  static Future<void> _runPostSignInInitialization(
    _PostSignInRequest request,
  ) async {
    final user = currentUser;
    if (user == null || user.uid != request.uid) {
      postSignInState.value = PostSignInState.idle;
      return;
    }

    cloudRecovery.start(user.uid);
    final sessionCurrent = captureSession();
    final generation = ++_postSignInGeneration;
    bool isCurrent() =>
        sessionCurrent() &&
        generation == _postSignInGeneration &&
        currentUser?.uid == request.uid;
    var isReviewSession = false;
    final canUseE2EEStorage =
        !kIsWeb || E2EESecureStorage.isWebStorageConfigured;
    final coordinator = PostSignInCoordinator(
      validateIdentity: PostSignInOperation('validate-identity', () async {
        if (hasDifferentLocalAccount) {
          throw StateError('Local account mismatch');
        }
        request.onStatusChange?.call(AuthProgress.verifying);
        await user.getIdToken(true).timeout(const Duration(seconds: 10));
        requireCurrentSession(isCurrent);
        if (kIsWeb) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
        requireCurrentSession(isCurrent);
        await _setEmulatorProClaims(user, request.onStatusChange);
        requireCurrentSession(isCurrent);
        isReviewSession = await ReviewAccess.authorize(user);
        requireCurrentSession(isCurrent);
        ReviewAccess.requireAuthorizedReviewIdentity(user, isReviewSession);
      }),
      initializeAccount: PostSignInOperation('initialize-account', () async {
        request.onStatusChange?.call(AuthProgress.checkingAccount);
        await FirebaseEmulatorConfig.verifyAuthenticatedFirestore(user);
        requireCurrentSession(isCurrent);
        if (isReviewSession) {
          final reviewAuthorization = ReviewAccess.authorizationFor(user);
          if (reviewAuthorization == null) {
            throw StateError('Review authorization was not retained');
          }
          PlanService.instance.activateReviewSession(reviewAuthorization);
          _freshSignInUid = null;
          return;
        }
        await _ensureUserExists(user, request.onStatusChange, request.provider);
        requireCurrentSession(isCurrent);
        if (_freshSignInUid == user.uid) {
          await _resetSyncForLogin();
          requireCurrentSession(isCurrent);
          _freshSignInUid = null;
        }
      }),
      initializeEncryption: PostSignInOperation(
        'initialize-encryption',
        () async {
          request.onStatusChange?.call(AuthProgress.protectingNotes);
          if (isReviewSession) {
            await E2EEService.instance.initializeReviewSession();
          } else {
            await E2EEService.instance.initialize();
          }
        },
      ),
      auxiliaryServices: [
        PostSignInOperation('external-sync', () async {
          if (!isReviewSession) await ExternalSyncService.instance.resume();
        }),
        PostSignInOperation('refresh-linked-providers', () async {
          if (!isReviewSession) await refreshLinkedProviders();
        }),
        PostSignInOperation('start-subscription-listener', () async {
          if (!isReviewSession) {
            await PlanService.instance.startSubscriptionListener();
          }
        }),
        PostSignInOperation('device-approval-notifications', () async {
          if (!isReviewSession) {
            await DeviceApprovalNotificationService().init();
          }
        }),
        PostSignInOperation('note-sync', () async {
          if (!isReviewSession) {
            cloudRecovery.start(user.uid);
            await cloudRecovery.check();
            await NoteSyncService().init();
          }
        }),
        PostSignInOperation('label-sync', () async {
          if (!isReviewSession) await LabelSyncService().init();
        }),
        PostSignInOperation('note-sort-sync', () async {
          if (!isReviewSession) await NoteSortService().startCloudSync();
        }),
      ],
      isFatalIdentityFailure: _isDefinitiveIdentityFailure,
      isAccountDeletionInProgress: isAccountDeletionInProgress,
      isConnectionFailure: isCloudConnectionFailure,
      isSessionCurrent: isCurrent,
      signOut: signOut,
      clearSignInProgress: () async {
        if (canUseE2EEStorage) {
          await E2EESecureStorage.instance.setSignInProgress(false);
        }
      },
      onStateChanged: (state) {
        if (!isCurrent()) return;
        postSignInState.value = state;
      },
      reportFailure: (stage, operation, error, stackTrace) => AppLogger.error(
        '[POST_SIGN_IN] ${stage.name}/$operation failed',
        error,
        stackTrace,
      ),
    );

    await runCloudOperation(isCurrent, coordinator.run);
    if (!isCurrent()) return;

    // Token revocation remains active even while the user is on a recoverable
    // startup screen.
    _startTokenRevocationListener(request.uid);
    try {
      final idTokenResult = await user.getIdTokenResult().timeout(
        const Duration(seconds: 10),
      );
      if (isCurrent()) _cachedTokenAuthTime = idTokenResult.authTime;
    } catch (error, stackTrace) {
      await AppLogger.error(
        '[POST_SIGN_IN] Failed to cache token auth time',
        error,
        stackTrace,
      );
    }
  }

  static bool _isDefinitiveIdentityFailure(Object error) {
    if (error is ReviewAuthorizationException) return true;
    if (error is! FirebaseAuthException) return false;
    return const {
      'user-disabled',
      'user-not-found',
      'invalid-user-token',
      'user-token-expired',
    }.contains(error.code);
  }

  static String _providerNameFor(User user) {
    final providerId = user.providerData
        .map((provider) => provider.providerId)
        .firstWhere(
          (providerId) => providerId.isNotEmpty,
          orElse: () => 'unknown',
        );
    return switch (providerId) {
      'password' => 'email',
      'google.com' => 'google',
      'apple.com' => 'apple',
      'facebook.com' => 'facebook',
      'github.com' => 'github',
      'twitter.com' => 'twitter',
      _ => providerId,
    };
  }

  static Future<void> _ensureUserExists(
    User user,
    ValueChanged<AuthProgress>? onStatusChange,
    String provider,
  ) async {
    if (hasDifferentLocalAccount) {
      throw StateError('Sign out before opening a different local account');
    }
    final firestore = FirebaseBackend.firestore;
    AppLogger.log(
      "AuthService using databaseId: ${FirebaseBackend.databaseId}",
    );
    final userRef = firestore.collection('users').doc(user.uid);

    int attempts = 0;
    while (attempts < 3) {
      try {
        attempts++;

        onStatusChange?.call(AuthProgress.checkingAccount);

        // Account creation requires confirmed absence on the server.
        AppLogger.log(
          "[AUTH] Fetching user document for UID: ${user.uid} (Attempt $attempts)",
        );
        final doc = await readCloudDocument(
          userRef,
          isCurrent: cloudOperationIsCurrent,
        );
        AppLogger.log(
          "[AUTH] Fetched user document for UID: ${user.uid}, exists: ${doc.exists}",
        );
        if (!doc.exists) {
          onStatusChange?.call(AuthProgress.checkingAccount);
          await userRef
              .set({
                'email': user.email,
                'displayName': user.displayName,
                'photoURL': user.photoURL,
                'provider': provider,
                'createdAt': FieldValue.serverTimestamp(),
                'lastSeen': FieldValue.serverTimestamp(),
              })
              .timeout(const Duration(seconds: 30));
          // Trial subscription is automatically set up by Cloud Functions (beforeUserCreated)
        } else {
          // Check if user had scheduled deletion and cancel it via Cloud Function
          final data = doc.data();
          if (data != null && data['scheduledDeletion'] != null) {
            onStatusChange?.call(AuthProgress.checkingAccount);
            AppLogger.log(
              "[AUTH] Found scheduled deletion, calling cancelScheduledDeletion Cloud Function",
            );
            // Only the backend can cancel: a direct write could erase a worker's
            // irreversible deletion claim after cancellation was rejected.
            await callCloudFunction('cancelScheduledDeletion');
            AppLogger.log(
              "[AUTH] Account deletion cancelled for user: ${user.uid}",
            );
          } else {
            AppLogger.log(
              "[AUTH] No scheduled deletion found for user: ${user.uid}",
            );
            await userRef
                .update({'lastSeen': FieldValue.serverTimestamp()})
                .timeout(const Duration(seconds: 30));
          }
        }

        requireCloudOperation();
        // Cache user profile locally
        final prefs = await SharedPreferences.getInstance();

        requireCloudOperation();
        await prefs.setString(
          FirebaseScopedPreferences.key('user_email'),
          user.email ?? '',
        );
        requireCloudOperation();
        await prefs.setString(
          FirebaseScopedPreferences.key('user_displayName'),
          user.displayName ?? '',
        );
        requireCloudOperation();
        await prefs.setString(
          FirebaseScopedPreferences.key('user_photoURL'),
          user.photoURL ?? '',
        );
        requireCloudOperation();
        await prefs.setString(
          FirebaseScopedPreferences.key('user_uid'),
          user.uid,
        );

        requireCloudOperation();
        _cachedUserId = user.uid;
        _cachedProfile = {
          'email': user.email ?? '',
          'displayName': user.displayName ?? '',
          'photoURL': user.photoURL ?? '',
        };

        if (user.photoURL != null) {
          unawaited(ensureProfileImageCached());
        }

        return; // Success
      } catch (e) {
        if (isAccountDeletionInProgress(e) ||
            e is CloudOperationCancelled ||
            isCloudConnectionFailure(e)) {
          rethrow;
        }
        AppLogger.log("[AUTH] Attempt $attempts failed: $e");

        // If it's the last attempt, or if it's a permission error (not transient), fail.
        if (attempts >= 3 || e.toString().contains("permission-denied")) {
          AppLogger.error('Error creating/updating user profile', e);

          throw StateError('Account initialization failed');
        }

        onStatusChange?.call(AuthProgress.checkingAccount);
        await Future.delayed(const Duration(seconds: 2));
      }
    }
  }

  /// Starts a Firestore listener to detect when tokens are revoked.
  /// When tokensRevokedAt is set in Firestore and is after our cached auth time,
  /// it means our session has been invalidated and we should sign out.
  static void _startTokenRevocationListener(String userId) {
    // Cancel any existing listener
    _tokenRevocationSubscription?.cancel();

    final firestore = FirebaseBackend.firestore;
    final isCurrent = captureSession();

    _tokenRevocationSubscription = firestore
        .collection('users')
        .doc(userId)
        .snapshots(includeMetadataChanges: true)
        .listen(
          (snapshot) async {
            if (!isCurrent() ||
                currentUser?.uid != userId ||
                snapshot.metadata.isFromCache ||
                snapshot.metadata.hasPendingWrites) {
              return;
            }
            _cacheLinkedProviders(snapshot);
            await _checkAndHandleRevocation(snapshot.data());
          },
          onError: (Object error, StackTrace stack) {
            if (!isCurrent()) return;
            if (isCloudConnectionFailure(error)) {
              cloudRecovery.connectionLost();
            }
            AppLogger.error(
              'Token revocation listener unavailable',
              error,
              stack,
            );
          },
        );

    AppLogger.log("Started token revocation listener for user: $userId");
  }

  /// Checks if tokens have been revoked and signs out if needed
  static Future<void> _checkAndHandleRevocation(
    Map<String, dynamic>? data,
  ) async {
    if (data == null) return;

    final tokensRevokedAt = data['tokensRevokedAt'] as Timestamp?;
    if (tokensRevokedAt == null) return;

    // If we have a cached auth time and tokens were revoked after it,
    // this session should be invalidated
    if (_cachedTokenAuthTime != null) {
      final revokedTime = tokensRevokedAt.toDate();
      if (revokedTime.isAfter(_cachedTokenAuthTime!)) {
        AppLogger.log("Token revocation detected - forcing sign out");
        await signOut();
      }
    }
  }

  /// Call this when app resumes from background to check for revocation
  static Future<void> checkTokenRevocationOnResume() async {
    final user = currentUser;
    if (user == null) return;
    cloudRecovery.start(user.uid);
    await cloudRecovery.check();
  }

  /// Stops the token revocation listener
  static void _stopTokenRevocationListener() {
    _tokenRevocationSubscription?.cancel();
    _tokenRevocationSubscription = null;
    _cachedTokenAuthTime = null;
  }

  /// Ensures Firestore network is enabled (may have been left disabled after signout)
  static Future<void> _ensureNetworkEnabled() async {
    try {
      final firestore = FirebaseBackend.firestore;
      await firestore.enableNetwork();
    } catch (e) {
      AppLogger.error('Error enabling Firestore network: $e');
    }
  }

  static Future<void>? _signOutFuture;
  static SignOutSnapshot? _webSignOutSource;
  static String? _webSignOutJournal;
  static final signOutStage = ValueNotifier<SignOutStage?>(null);

  static Future<void> returnToLocalAccount() async {
    if (currentUser != null && hasDifferentLocalAccount) {
      await _auth.signOut();
    }
  }

  static Future<void> signOut({bool duringStartup = false}) {
    if (!duringStartup &&
        signOutStage.value == null &&
        currentUser != null &&
        hasDifferentLocalAccount) {
      return returnToLocalAccount();
    }
    return _finishLocalSignOut(reopenDatabase: !duringStartup);
  }

  // The recovery screen has explicitly confirmed discarding this library,
  // including when the restored Firebase identity differs from its owner.
  static Future<void> signOutUnavailableLibrary({
    required bool duringStartup,
  }) => _finishLocalSignOut(reopenDatabase: !duringStartup);

  /// Complete interrupted account transitions before exposing a library.
  static Future<Database> openDatabaseForStartup() async {
    final recovery = LocalStorageRecovery(await AppState.prefs);
    if (recovery.signOutPending) {
      await resumePendingSignOut(duringStartup: true);
    }
    verifyAccountFileDirectory(recovery.preferences);
    unawaited(resumeAccountFileCleanup(recovery.preferences));
    final db = await initDatabase(detectDataLoss: true);
    if (!recovery.pending) return db;
    await signOut();
    return AppState.db;
  }

  // Startup calls this before exposing local data when sign-out was interrupted.
  static Future<void> resumePendingSignOut({bool duringStartup = false}) async {
    final prefs = await AppState.prefs;
    if (kIsWeb) await FirebaseScopedPreferences.reload(prefs);
    if (signOutStage.value != null ||
        LocalStorageRecovery(prefs).signOutPending) {
      await _finishLocalSignOut(reopenDatabase: !duringStartup);
    }
  }

  static Future<void> _finishLocalSignOut({bool reopenDatabase = true}) {
    return _signOutFuture ??= _journaledSignOut(reopenDatabase: reopenDatabase)
        .whenComplete(() => _signOutFuture = null);
  }

  // A platform key deletion cannot be cancelled. Keep its actual Future until
  // it settles, even if waiting for it times out. Retry joins that operation.
  static SignOutProblem? _signOutProblem;
  static SignOutProblem? get signOutProblem => _signOutProblem;
  static Future<void>? _keyCleanup;
  @visibleForTesting
  static Duration signOutKeyTimeout = const Duration(seconds: 15);
  static Future<void> _clearSignOutKeys() {
    final cleanup = _keyCleanup ??= E2EEService.instance.dispose().whenComplete(
      () {
        _keyCleanup = null;
      },
    );
    return cleanup.timeout(signOutKeyTimeout);
  }

  static Future<void> _journaledSignOut({required bool reopenDatabase}) async {
    signOutStage.value = SignOutStage.working;
    try {
      final recovery = LocalStorageRecovery(await AppState.prefs);
      final scope = FirebaseScopedPreferences.scopeForPreferences(
        recovery.preferences,
      ).name;
      if (kIsWeb) {
        if (_signOutProblem == SignOutProblem.otherWindow) {
          await refreshAfterExternalSignOut(scope);
          return;
        }
        _webSignOutSource ??= recovery.signOutSnapshot;
      }
      // Serialize retries so a slow session teardown cannot race the next account.
      for (var attempt = 0; ; attempt++) {
        try {
          _signOutProblem = null;
          var superseded = false;
          final completed = await withSignOutLock(scope, () async {
            if (kIsWeb) {
              await FirebaseScopedPreferences.reload(recovery.preferences);
              superseded = !recovery.canContinueSignOut(
                _webSignOutSource!,
                ownJournal: _webSignOutJournal,
              );
              if (superseded) return;
            }
            final next = await recovery.beginSignOut();
            if (kIsWeb) _webSignOutJournal = next;
            await _performSignOut(next, reopenDatabase: reopenDatabase);
            await recovery.completeLogout();
            await recovery.finishSignOut();
          });
          if (!completed || superseded) {
            _signOutProblem = SignOutProblem.otherWindow;
            // Retry is observation-only from here, including if the other
            // window restores or creates notes before this tab tries again.
            await refreshAfterExternalSignOut(scope);
            return;
          }
          _webSignOutSource = null;
          _webSignOutJournal = null;
          unawaited(resumeAccountFileCleanup(recovery.preferences));
          break;
        } on TimeoutException {
          rethrow;
        } catch (_) {
          if (attempt == 1 || _signOutProblem == SignOutProblem.otherWindow) {
            rethrow;
          }
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
      }
      signOutStage.value = null;
      IntentHandlerService.instance.resumeAfterSignOut();
    } catch (_) {
      signOutStage.value = SignOutStage.retry;
      rethrow;
    }
  }

  static Future<void> _finishPendingSignOutWrites() async {
    try {
      await FirebaseBackend.firestore.waitForPendingWrites().timeout(
        const Duration(seconds: 3),
      );
    } catch (error) {
      AppLogger.log(
        'Firestore write flush unavailable during sign-out (${error.runtimeType})',
      );
    }
  }

  static Future<void> _performSignOut(
    String nextGeneration, {
    required bool reopenDatabase,
  }) async {
    signOutStage.value = SignOutStage.working;
    _sessionEpoch++;
    AttachmentRepairCoordinator.instance.reset();
    E2EEService.instance.resetInitialization();
    E2EEService.instance.deviceManager.invalidateSession();
    _postSignInGeneration++;
    cloudRecovery.stop();
    _cachedUserId = null;
    _freshSignInUid = null;
    _postSignInRequest = null;
    _postSignInFuture = null;
    postSignInState.value = PostSignInState.idle;
    try {
      // An import must end while its own library is still open.
      await IntentHandlerService.instance.pauseForSignOut().timeout(
        signOutKeyTimeout,
      );
      await Future.wait([
        SketchPreviewRepairService.stopStartupRepair().timeout(
          signOutKeyTimeout,
        ),
        ExternalSyncService.instance.stop(),
      ]);
      try {
        await ReminderSessionService.setSignedIn(false);
      } catch (error) {
        AppLogger.error('Could not persist signed-out reminder state', error);
      }

      // Stop token revocation listener
      _stopTokenRevocationListener();

      try {
        DeviceApprovalNotificationService().dispose();
      } catch (error, stack) {
        unawaited(
          AppLogger.error(
            'Could not dispose device approval notifications',
            error,
            stack,
          ),
        );
      }
      await ReminderSignOutCleanupService.cancelDeliveries();

      // Cancel all alarms
      try {
        if (isAlarmSupported) {
          await Alarm.stopAll();
        }
      } catch (e) {
        AppLogger.error('Error stopping alarms during signout: $e');
      }

      // Stop sync service listeners BEFORE signing out to prevent permission errors
      try {
        await NoteSyncService().dispose();
      } catch (e) {
        AppLogger.error('Error disposing NoteSyncService: $e');
      }

      try {
        await LabelSyncService().dispose();
      } catch (e) {
        AppLogger.error('Error disposing LabelSyncService: $e');
      }

      try {
        await NoteSortService().dispose();
      } catch (e) {
        AppLogger.error('Error disposing NoteSortService: $e');
      }

      try {
        NoteShareService().dispose();
      } catch (e) {
        AppLogger.error('Error disposing NoteShareService: $e');
      }

      try {
        PlanService.instance.dispose();
      } catch (e) {
        AppLogger.error('Error disposing PlanService: $e');
      }

      // Local key deletion must finish before another account can obtain keys.
      try {
        await _clearSignOutKeys();
      } catch (_) {
        _signOutProblem = SignOutProblem.secureStorage;
        rethrow;
      }

      try {
        await clearActiveOAuthTransactions();
      } catch (e) {
        AppLogger.error(
          'Error clearing active Firebase OAuth transactions during signout',
          e,
        );
      }

      // Sync listeners are stopped. Give queued writes a bounded chance to
      // finish while clearing local data, before releasing the Firebase user.
      final pendingWrites = _finishPendingSignOutWrites();
      signOutStage.value = SignOutStage.clearingDevice;
      // A later account may only open the namespace after these steps succeed.
      try {
        final database = AppState.get('db');
        if (database is Database && database.isOpen) await database.close();
        await deleteSignedOutDatabase(await activeDatabasePath());
      } catch (_) {
        _signOutProblem = SignOutProblem.database;
        rethrow;
      }
      await AppState.clearSignOutPreferences();
      final prefs = await AppState.prefs;
      LocalDataEncryption.resetScopedPreferenceCache();
      await AlarmIdService.resetForScopeChange(prefs: prefs);
      await prefs.setBool('has_launched_before', true);
      await retireAccountFiles(prefs, nextGeneration);

      // Invalidate avatar cache so new user gets fresh avatar
      UserAvatar.invalidateCache();

      // Clear cache
      _cachedProfile = null;
      _localPhotoPath = null;
      _localPhotoUid = null;
      _firestoreLinkedProviders = {};
      _primaryProvider = null;

      // Reset session invalid flag
      sessionInvalid.value = false;
      ReviewAccess.clear();

      await AppState.reset();

      signOutStage.value = SignOutStage.finishing;
      await pendingWrites;

      // Sign Out
      if (!kIsWeb &&
          (Platform.isAndroid || Platform.isIOS || Platform.isMacOS)) {
        try {
          await _googleSignIn.signOut();
        } catch (error) {
          AppLogger.error(
            'Could not sign out of the native Google session',
            error,
          );
        }
      }
      await _auth.signOut();

      if (reopenDatabase) {
        await initDatabase();
        await NoteSortService().init();
      }
    } catch (e) {
      AppLogger.error('Error signing out', e);
      // Ensure we at least sign out from Firebase even if cleanup fails.
      // The account gate stays closed until unfinished local cleanup succeeds.
      try {
        await _auth.signOut();
        ReviewAccess.clear();
      } catch (authError) {
        ReviewAccess.clear();
        AppLogger.error(
          'Error signing out from Firebase after cleanup failure',
          authError,
        );
        rethrow;
      }

      // Keep the durable marker and the account gate until a full retry succeeds.
      rethrow;
    } finally {
      sessionInvalid.value = false;
      // The preference drain owns checkpoint removal. Waiting on it again here
      // would swallow its timeout and prevent the sign-out screen from offering Retry.
      RemoteSyncCacheService().resetAfterSignOut();
    }
  }
}
