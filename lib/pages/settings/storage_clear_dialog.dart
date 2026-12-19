import 'dart:async';

import 'package:flutter/material.dart';

import '../../components/otp_input_field.dart';
import '../../services/external_sync/library_sync_session.dart';
import '../../services/external_sync/storage_connection_controller.dart';
import '../../services/external_sync/sync_provider_adapter.dart';
import '../../utils/l10n_helper.dart';

/// New clears require OTP; retries resume the same server-authorized operation.
class StorageClearDialog extends StatefulWidget {
  const StorageClearDialog({
    super.key,
    required this.session,
    required this.provider,
  });
  final LibrarySyncSession session;
  final String provider;
  @override
  State<StorageClearDialog> createState() => _StorageClearDialogState();
}

class _StorageClearDialogState extends State<StorageClearDialog> {
  final _code = TextEditingController();
  String? _requestId, _error;
  bool _busy = false;
  bool _unavailable = false;
  bool _requiresVerification = false;
  bool _uncertain = false;
  late bool _resume;
  bool get _resuming => !_requiresVerification && (_uncertain || _resume);

  @override
  void initState() {
    super.initState();
    // Keep the user's chosen operation stable while remote metadata changes.
    _resume =
        widget.session.connections.connections[widget.provider]?.state ==
        'clearing';
    _refreshResendTimer();
  }

  bool _dismissed = false;
  bool get _canDismiss =>
      !_busy || (_stage != null && _stage != StorageClearStage.verifying);
  StorageClearStage? _stage;
  Timer? _resendTimer;
  int _resendSeconds = 0;
  @override
  void dispose() {
    _resendTimer?.cancel();
    _code.dispose();
    super.dispose();
  }

  void _refreshResendTimer() {
    _resendTimer?.cancel();
    _resendSeconds = widget.session.connections.clearOtpRetrySeconds(
      widget.provider,
    );
    if (_resendSeconds == 0) return;
    _resendTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      setState(
        () => _resendSeconds = widget.session.connections.clearOtpRetrySeconds(
          widget.provider,
        ),
      );
      if (_resendSeconds == 0) timer.cancel();
    });
  }

  String get _unavailableMessage =>
      const [
        'ready',
        'clearing',
      ].contains(widget.session.connections.connections[widget.provider]?.state)
      ? context.l10n.externalSyncUnavailable
      : context.l10n.externalSyncFailure('reconnectRequired');

  Future<void> _send() async {
    if (_busy || _unavailable || _resendSeconds > 0) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await widget.session.connections.requestClearOtp(
        widget.provider,
      );
      if (!mounted) return;
      setState(() {
        _requestId = result['requestId'] as String;
        _code.clear();
        _refreshResendTimer();
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _unavailable =
              error is SyncProviderFailure &&
              error.kind == SyncProviderFailureKind.reconnectRequired;
          _refreshResendTimer();
          _error = _unavailable
              ? _unavailableMessage
              : error is SyncProviderFailure &&
                    error.kind == SyncProviderFailureKind.rateLimited &&
                    _resendSeconds > 0
              ? null // The button displays the server's remaining cooldown.
              : context.l10n.externalSyncClearSendError;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clear() async {
    final resuming = _resuming;
    if (_busy ||
        _unavailable ||
        (!resuming && (_requestId == null || _code.text.length != 6))) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final session = widget.session;
    final provider = widget.provider;
    final initialConnection = session.connections.connections[provider];
    if (initialConnection == null) {
      setState(() {
        _busy = false;
        _unavailable = true;
        _error = _unavailableMessage;
      });
      return;
    }
    final connectionId = initialConnection.replicaId;
    final route = ModalRoute.of(context);
    final navigator = Navigator.of(context);
    try {
      Future<void> drain() async {
        await session.scheduler.waitForIdle(connectionId: connectionId);
        await session.engine.waitForIdle(connectionId: connectionId);
      }

      void progress(StorageClearStage stage) {
        if (mounted && !_dismissed) {
          setState(() {
            _stage = stage;
            if (stage != StorageClearStage.verifying) {
              _requiresVerification = false;
              _uncertain = false;
              _resume = true;
              _refreshResendTimer();
            }
          });
        }
      }

      if (resuming) {
        await session.connections.resumeSyncedDataClear(
          provider,
          drain,
          onProgress: progress,
        );
      } else {
        await session.connections.clearSyncedData(
          provider,
          _requestId!,
          _code.text,
          drain,
          onProgress: progress,
        );
      }
      if (mounted && !_dismissed && route?.isActive == true) {
        if (route!.isCurrent) {
          navigator.pop(true);
        } else {
          navigator.removeRoute(route, true);
        }
      }
    } catch (error) {
      if (mounted && !_dismissed) {
        setState(() {
          // Remote metadata may belong to another device's operation. Only
          // this attempt's acknowledged progress proves its code was accepted.
          final started =
              _stage != null && _stage != StorageClearStage.verifying;
          final uncertain = error is StorageClearNotConfirmed;
          _unavailable =
              error is SyncProviderFailure &&
              error.kind == SyncProviderFailureKind.reconnectRequired &&
              error is! StorageClearVerificationRequired &&
              error is! StorageClearCodeRejected;
          if (error is StorageClearVerificationRequired) {
            _requiresVerification = true;
            _uncertain = false;
          } else if (started || uncertain) {
            _requiresVerification = false;
            _uncertain = uncertain;
            _resume = true;
          }
          _error = error is StorageClearVerificationRequired
              ? context.l10n.externalSyncClearVerificationRequired
              : _unavailable
              ? _unavailableMessage
              : error is SyncProviderFailure &&
                    error.kind == SyncProviderFailureKind.rateLimited
              ? context.l10n.externalSyncClearRateLimited
              : started || resuming || _resuming
              ? context.l10n.externalSyncClearRetryError
              : context.l10n.externalSyncClearCodeError;
          if (started || uncertain) _requestId = null;
          _code.clear();
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _stage = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final resuming = _resuming;
    final verifying = !_unavailable && !resuming && _requestId != null;
    return PopScope(
      canPop: _canDismiss,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _dismissed = true;
      },
      child: AlertDialog(
        scrollable: true,
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        titlePadding: const EdgeInsets.fromLTRB(24, 20, 24, 0),
        contentPadding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
        actionsPadding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
        title: Text(
          verifying && _stage == null
              ? l10n.externalSyncClearVerifyTitle
              : l10n.externalSyncClear,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.titleLarge,
        ),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_stage != null) ...[
                Text(switch (_stage!) {
                  StorageClearStage.verifying =>
                    l10n.externalSyncClearVerifying,
                  StorageClearStage.waiting => l10n.externalSyncClearWaiting,
                  StorageClearStage.deleting => l10n.externalSyncClearing,
                  StorageClearStage.finishing =>
                    l10n.externalSyncClearFinishing,
                }),
                const SizedBox(height: 12),
                const LinearProgressIndicator(),
                const SizedBox(height: 12),
                if (_canDismiss) Text(l10n.externalSyncClearWorkingHint),
              ] else if (!resuming || _error == null)
                Text(
                  resuming
                      ? l10n.externalSyncClearRetryError
                      : verifying
                      ? l10n.externalSyncClearCodeSent
                      : l10n.externalSyncClearMessage,
                ),
              if (verifying && _stage == null) ...[
                const SizedBox(height: 16),
                OtpInputField(
                  controller: _code,
                  compact: true,
                  enabled: !_busy,
                  autofocus: true,
                  onChanged: (_) => setState(() {}),
                  onSubmitted: _clear,
                ),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: TextButton(
                    onPressed: _busy || _resendSeconds > 0 ? null : _send,
                    child: Text(
                      _resendSeconds > 0
                          ? l10n.resendCodeIn(_resendSeconds)
                          : l10n.resendCode,
                    ),
                  ),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
              if (resuming && _uncertain && !_busy && !_unavailable)
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: TextButton(
                    onPressed: () => setState(() {
                      // This only chooses verification; sending a code and
                      // starting a new clear still require explicit actions.
                      _requiresVerification = true;
                      _uncertain = false;
                      _requestId = null;
                      _error = null;
                      _code.clear();
                    }),
                    child: Text(l10n.externalSyncClearUseNewCode),
                  ),
                ),
            ],
          ),
        ),
        // One footer row prevents AlertDialog's OverflowBar stacking three
        // long actions and squeezing the code field behind the keyboard.
        actions: [
          Row(
            children: [
              Expanded(
                child: TextButton(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 12,
                    ),
                  ),
                  onPressed: !_canDismiss
                      ? null
                      : () {
                          _dismissed = true;
                          Navigator.pop(context);
                        },
                  child: Text(
                    _busy && _canDismiss ? l10n.close : l10n.cancel,
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 12,
                    ),
                    backgroundColor: verifying
                        ? Theme.of(context).colorScheme.error
                        : null,
                    foregroundColor: verifying
                        ? Theme.of(context).colorScheme.onError
                        : null,
                  ),
                  onPressed:
                      _busy ||
                          _unavailable ||
                          (!resuming && !verifying && _resendSeconds > 0)
                      ? null
                      : resuming
                      ? _clear
                      : !verifying
                      ? _send
                      : _code.text.length == 6
                      ? _clear
                      : null,
                  child: _busy
                      ? SizedBox.square(
                          dimension: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            semanticsLabel: verifying
                                ? l10n.externalSyncClearing
                                : l10n.sendingVerificationCode,
                          ),
                        )
                      : Text(
                          resuming
                              ? l10n.retry
                              : verifying
                              ? l10n.clear
                              : _resendSeconds > 0
                              ? l10n.resendCodeIn(_resendSeconds)
                              : l10n.externalSyncClearSendCode,
                          textAlign: TextAlign.center,
                        ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
