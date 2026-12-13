import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:better_keep/services/external_sync/storage_authorization.dart';
import 'package:better_keep/services/external_sync/storage_connection_controller.dart';
import 'package:better_keep/services/external_sync/storage_credential_broker.dart';
import 'package:better_keep/services/external_sync/sync_cipher.dart';
import 'package:better_keep/services/external_sync/sync_provider_adapter.dart';
import 'package:better_keep/services/firebase_sync_preference.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/storage_authorization.dart';
import 'support/webdav_server.dart';

void main() {
  late SyncCipher cipher;
  late StorageConnectionController controller;
  late StreamController<Map<String, Map<String, dynamic>>> metadata;
  late Map<String, Map<String, dynamic>> server;
  late Map<String, Map<String, dynamic>> records;
  late FakeStorageAuthorization authorization;
  late List<String> calls;
  late bool current;
  bool metadataOffline = false;
  late StorageBrokerCall invoke;
  late Future<void> Function(StorageDavAccess) probe;
  Map<String, dynamic> grant() => {
    'type': 'oauth',
    'grant': 'test',
    'clientId': 'client',
    'accountId': 'account',
    'accountLabel': 'private@example.com',
    'accessToken': 'private-access',
    'refreshToken': 'private-refresh',
    'expiresAt': DateTime.now()
        .add(const Duration(hours: 1))
        .millisecondsSinceEpoch,
  };
  Future<Map<String, dynamic>> connection(
    String provider, {
    int generation = 1,
    bool enabled = true,
    String state = 'ready',
  }) async => {
    'provider': provider,
    'connectionId': provider,
    'libraryId': cipher.libraryId,
    'generation': generation,
    'enabled': enabled,
    'state': state,
    'updatedAt': generation,
    'accountLabel': '',
    'credentialVersion': 2,
    'clientId': provider == 'nextcloud' ? '' : 'client',
    'encryptedCapability': await cipher.encryptCapability(
      provider,
      SyncCipher.newCapability(),
    ),
  };
  StorageConnectionController create({
    FirebaseSyncPreference? preference,
    http.Client Function()? client,
    DateTime Function()? now,
  }) => StorageConnectionController(
    now: now,
    cipher: cipher,
    deviceId: 'device',
    isCurrent: () => current,
    call: (n, d) => invoke(n, d),
    readConnection: (provider) async {
      if (metadataOffline) throw TimeoutException('Metadata offline');
      return server[provider];
    },
    metadata: metadata.stream,
    launchAuthorization: (_) async => true,
    authorization: authorization,
    preference: preference,
    createClient: client,
    probeNextcloud: (access) => probe(access),
  );
  setUp(() async {
    cipher = await SyncCipher.create('user', Uint8List(32));
    current = true;
    metadataOffline = false;
    metadata = StreamController.broadcast(sync: true);
    server = {};
    records = {};
    calls = [];
    authorization = FakeStorageAuthorization()..consent = () async => grant();
    probe = (_) async {};
    invoke = (name, data) async {
      calls.add(name);
      expect(jsonEncode(data), isNot(contains('private-access')));
      expect(jsonEncode(data), isNot(contains('private-refresh')));
      expect(jsonEncode(data), isNot(contains('private@example.com')));
      final provider = data['provider'] as String;
      if (name == 'registerEncryptedStorageConnection') {
        final value = {
          ...await connection(provider, generation: data['generation']),
          'encryptedCapability': data['encryptedCapability'],
          'clientId': data['clientId'],
        };
        records[provider] = {
          'generation': data['generation'],
          'clientId': data['clientId'],
          'revision': 1,
          'encryptedCredentials': data['encryptedCredentials'],
        };
        server[provider] = value;
        return value;
      }
      if (name == 'getEncryptedStorageCredentials') return records[provider];
      if (name == 'setStorageConnectionEnabled') {
        server[provider] = {
          ...server[provider]!,
          'enabled': data['enabled'],
          'updatedAt': 10,
        };
        return {'success': true};
      }
      if (name == 'beginStorageDisconnect' ||
          name == 'disconnectStorageConnection') {
        server[provider] = {
          ...server[provider]!,
          'enabled': false,
          'state': name == 'beginStorageDisconnect'
              ? 'disconnecting'
              : 'disconnected',
          'updatedAt': 20,
        };
        return {'success': true};
      }
      throw StateError('Unexpected call');
    };
    controller = create();
  });
  tearDown(() async {
    controller.dispose();
    await metadata.close();
    cipher.dispose();
  });

  test('logout verifies only the selected connection and fails closed if it is unavailable', () async {
    final dropbox = await connection('dropbox');
    metadata.add({'dropbox': dropbox, 'webdav': {}});
    expect(controller.canVerifyBackup('dropbox'), isTrue);
    expect(controller.canVerifyBackup('webdav'), isFalse);
    metadata.add({
      'dropbox': {...dropbox, 'enabled': false},
    });
    expect(controller.canVerifyBackup('dropbox'), isFalse);
    metadata.add({
      'dropbox': {...dropbox, 'state': 'disconnected'},
    });
    expect(controller.canVerifyBackup('dropbox'), isFalse);
    metadata.add({});
    expect(controller.canVerifyBackup('dropbox'), isFalse);
  });

  test('passes the exchange receipt with encrypted registration', () async {
    authorization.consent = () async => {
      ...grant(),
      'exchangeProof': 'signed-receipt',
    };
    final original = invoke;
    Map<String, dynamic>? registration;
    invoke = (name, data) async {
      if (name == 'registerEncryptedStorageConnection') {
        registration = Map.of(data);
      }
      return original(name, data);
    };
    await controller.prepareOAuth('google_drive');
    await controller.authorizeOAuth('google_drive');
    expect(registration?['exchangeProof'], 'signed-receipt');
    expect(registration, isNot(contains('refreshToken')));
    final stored = await cipher.decryptCredentials(
      provider: 'google_drive',
      generation: 1,
      clientId: 'client',
      encrypted: records['google_drive']!['encryptedCredentials'],
    );
    expect(stored, isNot(contains('exchangeProof')));
    expect(stored['refreshToken'], 'private-refresh');
  });

  test('capacity failures do not stop sync or request reconnection', () async {
    var status = 200, requests = 0;
    controller.dispose();
    controller = create(
      client: () => MockClient((request) async {
        requests++;
        expect(request.url.path, '/2/users/get_space_usage');
        return http.Response(
          '{"used":100,"allocation":{".tag":"individual","allocated":1000}}',
          status,
        );
      }),
    );
    await controller.prepareOAuth('dropbox');
    await controller.authorizeOAuth('dropbox');
    expect((await controller.readStorageUsage('dropbox'))!.freeBytes, 900);
    status = 503;
    expect(await controller.readStorageUsage('dropbox'), isNull);
    expect(controller.errors, isEmpty);
    expect(controller.adapters, isNotEmpty);
    await controller.setEnabled('dropbox', false);
    expect(await controller.readStorageUsage('dropbox'), isNull);
    expect(requests, 2);
  });

  for (final lostFinish in [false, true]) {
    test(
      'OTP rejection cannot delete; resume stays off (lost finish=$lostFinish)',
      () async {
        var deletes = 0;
        var rejectDelete = true;
        var finishes = 0;
        var drained = false;
        controller.dispose();
        controller = create(
          client: () => MockClient((request) async {
            expect(drained, true);
            expect(request.url.path, '/2/files/delete_batch');
            deletes++;
            return http.Response(
              '{".tag":"complete","entries":[{".tag":"success"}]}',
              rejectDelete ? 503 : 200,
            );
          }),
        );
        await controller.prepareOAuth('dropbox');
        await controller.authorizeOAuth('dropbox');
        final base = invoke;
        final operation = 'c' * 64;
        invoke = (name, data) async {
          if (name == 'requestStorageClearOtp') return {'requestId': 'request'};
          if (name == 'beginStorageClear') {
            if (data['code'] != '123456') {
              throw FirebaseFunctionsException(
                code: 'permission-denied',
                message: 'Invalid code',
                details: {'reason': 'clear_code_rejected'},
              );
            }
            server['dropbox'] = {
              ...server['dropbox']!,
              'state': 'clearing',
              'enabled': false,
              'clearOperationId': operation,
              'updatedAt': 10,
            };
            metadata.add(server);
            return {'operationId': operation};
          }
          if (name == 'resumeStorageClear') {
            expect(data['operationId'], operation);
            expect(data.containsKey('code'), false);
            return {'operationId': operation};
          }
          if (name == 'finishStorageClear') {
            finishes++;
            expect(deletes, 2);
            server['dropbox'] = {
              ...server['dropbox']!,
              'state': 'ready',
              'enabled': false,
              'clearOperationId': '',
              'storageEpoch': 'd' * 64,
              'credentialVersion': 3,
              'updatedAt': 20,
            };
            metadata.add(server);
            if (lostFinish) throw TimeoutException('Lost finish response');
            return {'success': true};
          }
          return base(name, data);
        };
        await controller.requestClearOtp('dropbox');
        await expectLater(
          controller.clearSyncedData('dropbox', 'request', '000000', () async {
            drained = true;
          }),
          throwsA(isA<SyncProviderFailure>()),
        );
        expect(deletes, 0);
        expect(controller.clearOtpRetrySeconds('dropbox'), greaterThan(0));
        expect(drained, false);
        expect(controller.errors, isEmpty);
        await expectLater(
          controller.clearSyncedData('dropbox', 'request', '123456', () async {
            drained = true;
          }),
          throwsA(isA<SyncProviderFailure>()),
        );
        expect(deletes, 1);
        expect(controller.clearOtpRetrySeconds('dropbox'), 0);
        expect(finishes, 0);
        expect(controller.connections['dropbox']!.state, 'clearing');
        expect(controller.connections['dropbox']!.enabled, false);
        expect(controller.adapters, isEmpty);
        rejectDelete = false;
        // Recreate the controller to prove no in-memory OTP grant is needed.
        controller.dispose();
        controller = create(
          client: () => MockClient((request) async {
            expect(drained, true);
            deletes++;
            return http.Response(
              '{".tag":"complete","entries":[{".tag":"success"}]}',
              200,
            );
          }),
        );
        metadata.add(server);
        await controller.resumeSyncedDataClear('dropbox', () async {
          drained = true;
        });
        expect(deletes, 2);
        expect(finishes, 1);
        expect(controller.connections['dropbox']!.enabled, false);
        expect(
          controller.connections['dropbox']!.replicaId,
          'dropbox:1:${'d' * 64}',
        );
        expect(controller.adapters, isEmpty);
      },
    );
  }

  test(
    'clear OTP cooldown is shared by callers and expires at its deadline',
    () async {
      var time = DateTime.utc(2026);
      controller.dispose();
      controller = create(now: () => time);
      await controller.prepareOAuth('dropbox');
      await controller.authorizeOAuth('dropbox');
      var requests = 0;
      invoke = (name, data) async {
        expect(name, 'requestStorageClearOtp');
        requests++;
        return {'requestId': 'request'};
      };
      await controller.requestClearOtp('dropbox');
      time = time.add(const Duration(seconds: 30));
      expect(controller.clearOtpRetrySeconds('dropbox'), 30);
      expect(controller.clearOtpRetrySeconds('webdav'), 0);
      await expectLater(
        controller.requestClearOtp('dropbox'),
        throwsA(isA<SyncProviderFailure>()),
      );
      expect(requests, 1);
      time = time.add(const Duration(seconds: 30));
      await controller.requestClearOtp('dropbox');
      expect(requests, 2);
    },
  );

  for (final (error, seconds) in [
    (TimeoutException('Response lost'), 60),
    (
      FirebaseFunctionsException(
        message: 'Synthetic failure',
        code: 'unavailable',
        details: {'retryAfterMs': 17000},
      ),
      17,
    ),
    (
      FirebaseFunctionsException(
        message: 'Synthetic failure',
        code: 'aborted',
        details: {'retryAfterMs': 30000},
      ),
      30,
    ),
    (
      FirebaseFunctionsException(
        message: 'Synthetic failure',
        code: 'permission-denied',
      ),
      0,
    ),
  ]) {
    test(
      'OTP failure retains the applicable cooldown ($seconds seconds)',
      () async {
        var time = DateTime.utc(2026);
        controller.dispose();
        controller = create(now: () => time);
        await controller.prepareOAuth('dropbox');
        await controller.authorizeOAuth('dropbox');
        var requests = 0;
        invoke = (name, data) async {
          requests++;
          if (requests == 1) throw error;
          return {'requestId': 'retry'};
        };
        await expectLater(
          controller.requestClearOtp('dropbox'),
          throwsA(isA<SyncProviderFailure>()),
        );
        expect(controller.clearOtpRetrySeconds('dropbox'), seconds);
        if (seconds > 0) {
          await expectLater(
            controller.requestClearOtp('dropbox'),
            throwsA(isA<SyncProviderFailure>()),
          );
          expect(requests, 1);
          time = time.add(Duration(seconds: seconds));
        }
        await controller.requestClearOtp('dropbox');
        expect(requests, 2);
      },
    );
  }

  for (final codeRejected in [false, true]) {
    test(
      'new begin distinguishes code rejection from access denial ($codeRejected)',
      () async {
        await controller.prepareOAuth('dropbox');
        await controller.authorizeOAuth('dropbox');
        invoke = (name, data) async {
          expect(name, 'beginStorageClear');
          throw FirebaseFunctionsException(
            message: 'Synthetic failure',
            code: 'permission-denied',
            details: {
              'reason': codeRejected ? 'clear_code_rejected' : 'denied',
            },
          );
        };
        for (final state in ['ready', 'clearing']) {
          server['dropbox'] = {
            ...server['dropbox']!,
            'state': state,
            'clearOperationId': state == 'clearing' ? 'c' * 64 : '',
            'updatedAt': state == 'clearing' ? 20 : 10,
          };
          metadata.add(server);
          await expectLater(
            controller.clearSyncedData(
              'dropbox',
              'request',
              '123456',
              () async {
                fail('Must not delete');
              },
            ),
            throwsA(
              isA<SyncProviderFailure>().having(
                (e) => e is StorageClearCodeRejected,
                'code rejected',
                codeRejected,
              ),
            ),
          );
          expect(
            controller.errors['dropbox'],
            !codeRejected && state == 'clearing'
                ? SyncProviderFailureKind.reconnectRequired
                : isNull,
            reason: 'Code rejection must not advertise reconnect during $state',
          );
        }
      },
    );
  }

  for (final state in ['ready', 'disconnecting', 'disconnected']) {
    test('resume denial cannot authorize an OTP in $state state', () async {
      await controller.prepareOAuth('dropbox');
      await controller.authorizeOAuth('dropbox');
      server['dropbox'] = {
        ...server['dropbox']!,
        'state': 'clearing',
        'clearOperationId': 'c' * 64,
        'updatedAt': 10,
      };
      metadata.add(server);
      server['dropbox'] = {
        ...server['dropbox']!,
        'state': state,
        'updatedAt': 20,
      };
      var resumes = 0;
      invoke = (name, data) async {
        expect(name, 'resumeStorageClear');
        resumes++;
        throw FirebaseFunctionsException(
          code: 'permission-denied',
          message: 'Account unavailable',
          details: {'reason': 'denied'},
        );
      };
      await expectLater(
        controller.resumeSyncedDataClear('dropbox', () async {
          fail('Must not delete');
        }),
        throwsA(
          isA<SyncProviderFailure>()
              .having(
                (e) => e.kind,
                'kind',
                SyncProviderFailureKind.reconnectRequired,
              )
              .having(
                (e) => e is StorageClearVerificationRequired,
                'OTP fallback',
                false,
              ),
        ),
      );
      expect(resumes, state == 'ready' ? 1 : 0);
    });
  }

  for (final rejected in [true, false]) {
    test(
      'resume validates server operation before deletion (rejected=$rejected)',
      () async {
        await controller.prepareOAuth('dropbox');
        await controller.authorizeOAuth('dropbox');
        server['dropbox'] = {
          ...server['dropbox']!,
          'state': 'clearing',
          'enabled': false,
          'clearOperationId': 'c' * 64,
          'updatedAt': 10,
        };
        metadata.add(server);
        invoke = (name, data) async {
          expect(name, 'resumeStorageClear');
          expect(data['operationId'], 'c' * 64);
          if (rejected) {
            throw FirebaseFunctionsException(
              code: 'permission-denied',
              message: 'Denied',
              details: {'reason': 'clear_verification_required'},
            );
          }
          return {'operationId': 'd' * 64};
        };
        var drained = false;
        await expectLater(
          controller.resumeSyncedDataClear('dropbox', () async {
            drained = true;
          }),
          rejected
              ? throwsA(isA<StorageClearVerificationRequired>())
              : throwsA(isA<StorageClearNotConfirmed>()),
        );
        expect(drained, false);
        expect(controller.connections['dropbox']!.clearOperationId, 'c' * 64);
        expect(
          controller.errors['dropbox'],
          rejected ? isNull : SyncProviderFailureKind.unavailable,
          reason: 'OTP verification is not a broken provider connection',
        );
      },
    );
  }

  for (final lostResponse in [false, true]) {
    test(
      'completed clear survives metadata outage (lost response=$lostResponse)',
      () async {
        var deletes = 0;
        controller.dispose();
        controller = create(
          client: () => MockClient((_) async {
            deletes++;
            return http.Response(
              '{".tag":"complete","entries":[{".tag":"success"}]}',
              200,
            );
          }),
        );
        await controller.prepareOAuth('dropbox');
        await controller.authorizeOAuth('dropbox');
        final base = invoke;
        invoke = (name, data) async {
          if (name == 'beginStorageClear') {
            server['dropbox'] = {
              ...server['dropbox']!,
              'state': 'clearing',
              'enabled': false,
              'clearOperationId': 'c' * 64,
              'updatedAt': 10,
            };
            return {'operationId': 'c' * 64};
          }
          if (name == 'finishStorageClear') {
            server['dropbox'] = {
              ...server['dropbox']!,
              'state': 'ready',
              'enabled': false,
              'clearOperationId': '',
              'storageEpoch': 'd' * 64,
              'credentialVersion': 3,
              'updatedAt': 20,
            };
            metadataOffline = true;
            if (lostResponse) throw TimeoutException('Lost finish response');
            return {'success': true};
          }
          if (name == 'resumeStorageClear') {
            expect(data['operationId'], 'c' * 64);
            return {'operationId': 'c' * 64, 'completed': true};
          }
          return base(name, data);
        };
        await expectLater(
          controller.clearSyncedData(
            'dropbox',
            'request',
            '123456',
            () async {},
          ),
          throwsA(isA<SyncProviderFailure>()),
        );
        expect(deletes, 1);
        metadataOffline = false;
        // Simulate a late update and new sync uploads before the visible Retry.
        server['dropbox'] = {
          ...server['dropbox']!,
          'enabled': true,
          'updatedAt': 21,
        };
        metadata.add(server);
        await controller.resumeSyncedDataClear('dropbox', () async {
          fail('Completed cleanup must not drain or delete');
        });
        expect(deletes, 1);
        expect(controller.connections['dropbox']!.enabled, true);
      },
    );
  }

  for (final replaced in [false, true]) {
    test(
      'finish checks replacement without rejecting re-enabled sync ($replaced)',
      () async {
        controller.dispose();
        controller = create(
          client: () => MockClient(
            (_) async => http.Response(
              '{".tag":"complete","entries":[{".tag":"success"}]}',
              200,
            ),
          ),
        );
        await controller.prepareOAuth('dropbox');
        await controller.authorizeOAuth('dropbox');
        final base = invoke;
        invoke = (name, data) async {
          if (name == 'beginStorageClear') {
            server['dropbox'] = {
              ...server['dropbox']!,
              'state': 'clearing',
              'enabled': false,
              'clearOperationId': 'c' * 64,
              'updatedAt': 10,
            };
            return {'operationId': 'c' * 64};
          }
          if (name == 'finishStorageClear') {
            // A completed, then B started before the finish response was delivered.
            server['dropbox'] = {
              ...server['dropbox']!,
              'state': replaced ? 'clearing' : 'ready',
              'enabled': !replaced,
              'clearOperationId': replaced ? 'e' * 64 : '',
              'storageEpoch': 'd' * 64,
              'credentialVersion': 3,
              'updatedAt': 30,
            };
            return {'success': true};
          }
          return base(name, data);
        };
        await expectLater(
          controller.clearSyncedData(
            'dropbox',
            'request',
            '123456',
            () async {},
          ),
          replaced
              ? throwsA(isA<StorageClearVerificationRequired>())
              : completes,
        );
        expect(controller.errors, isEmpty);
      },
    );
  }

  for (final scenario in [
    'active',
    'receipt-race',
    'begin-lost',
    'begin-unsent',
  ]) {
    test('old completion cannot satisfy a new clear ($scenario)', () async {
      await controller.prepareOAuth('dropbox');
      await controller.authorizeOAuth('dropbox');
      // Observe A, then its late completion without acknowledging it locally.
      server['dropbox'] = {
        ...server['dropbox']!,
        'enabled': false,
        'state': 'clearing',
        'clearOperationId': 'c' * 64,
        'updatedAt': 10,
      };
      metadata.add(server);
      server['dropbox'] = {
        ...server['dropbox']!,
        'state': 'ready',
        'clearOperationId': '',
        'storageEpoch': 'd' * 64,
        'updatedAt': 20,
      };
      metadata.add(server);
      void startNext() {
        server['dropbox'] = {
          ...server['dropbox']!,
          'state': 'clearing',
          'clearOperationId': 'e' * 64,
          'updatedAt': 30,
        };
        metadata.add(server);
      }

      var resumes = 0;
      invoke = (name, data) async {
        if (name == 'beginStorageClear') {
          if (scenario == 'begin-lost') startNext();
          throw TimeoutException('Begin response unavailable');
        }
        expect(name, 'resumeStorageClear');
        resumes++;
        if (scenario == 'begin-lost') {
          expect(data['operationId'], 'e' * 64);
          return {'operationId': 'e' * 64, 'completed': false};
        }
        expect(data['operationId'], 'c' * 64);
        if (scenario == 'active') {
          throw FirebaseFunctionsException(
            code: 'permission-denied',
            message: 'Operation replaced',
            details: {'reason': 'clear_verification_required'},
          );
        }
        if (scenario == 'receipt-race') startNext();
        return {'operationId': 'c' * 64, 'completed': true};
      };
      if (scenario == 'active') startNext();
      if (scenario.startsWith('begin-')) {
        await expectLater(
          controller.clearSyncedData(
            'dropbox',
            'new-request',
            '123456',
            () async {
              fail('Unacknowledged begin must not delete');
            },
          ),
          throwsA(isA<StorageClearNotConfirmed>()),
        );
      }
      var drained = false;
      await expectLater(
        controller.resumeSyncedDataClear('dropbox', () async {
          drained = true;
          // Stop before synthetic deletion; reaching this proves B was resumed.
          throw StateError('Stop at drain');
        }),
        scenario == 'begin-lost'
            ? throwsA(isA<SyncProviderFailure>())
            : throwsA(isA<StorageClearVerificationRequired>()),
      );
      expect(drained, scenario == 'begin-lost');
      expect(resumes, scenario == 'begin-unsent' ? 0 : 1);
    });
  }

  for (final code in [
    'not-found',
    'unimplemented',
    'internal',
    'unavailable',
    'permission-denied',
  ]) {
    test('resume failure $code chooses the correct recovery', () async {
      await controller.prepareOAuth('dropbox');
      await controller.authorizeOAuth('dropbox');
      server['dropbox'] = {
        ...server['dropbox']!,
        'state': 'clearing',
        'enabled': false,
        'clearOperationId': 'c' * 64,
        'updatedAt': 10,
      };
      metadata.add(server);
      invoke = (name, _) async {
        expect(name, 'resumeStorageClear');
        throw FirebaseFunctionsException(
          code: code,
          message: 'Synthetic failure',
        );
      };
      await expectLater(
        controller.resumeSyncedDataClear('dropbox', () async {
          fail('Rejected resume must not delete');
        }),
        code == 'not-found' || code == 'unimplemented'
            ? throwsA(isA<StorageClearVerificationRequired>())
            : code == 'permission-denied'
            ? throwsA(
                isA<SyncProviderFailure>().having(
                  (e) => e.kind,
                  'kind',
                  SyncProviderFailureKind.reconnectRequired,
                ),
              )
            : throwsA(isA<StorageClearNotConfirmed>()),
      );
    });
  }

  for (final malformed in [false, true]) {
    test(
      'unconfirmed begin reloads state without deleting (malformed=$malformed)',
      () async {
        await controller.prepareOAuth('dropbox');
        await controller.authorizeOAuth('dropbox');
        invoke = (name, _) async {
          expect(name, 'beginStorageClear');
          server['dropbox'] = {
            ...server['dropbox']!,
            'state': 'clearing',
            'enabled': false,
            'clearOperationId': 'c' * 64,
            'updatedAt': 10,
          };
          // Deliberately do not publish a metadata event.
          if (malformed) return {'operationId': ''};
          throw TimeoutException('Lost response');
        };
        var drained = false;
        await expectLater(
          controller.clearSyncedData('dropbox', 'request', '123456', () async {
            drained = true;
          }),
          throwsA(isA<StorageClearNotConfirmed>()),
        );
        expect(controller.connections['dropbox']!.state, 'clearing');
        expect(controller.isBusy('dropbox'), false);
        expect(drained, false);
      },
    );
  }

  testWidgets(
    'five-minute cleanup deadline prevents late deletion after stalled credentials',
    (tester) async {
      var requests = 0, finishes = 0;
      var waitingForCredentials = false;
      final credentials = Completer<Map<String, dynamic>>();
      controller.dispose();
      controller = create(
        client: () => MockClient((request) async {
          requests++;
          return http.Response(
            request.url.path.endsWith('/delete_batch')
                ? '{".tag":"async_job_id","async_job_id":"job"}'
                : '{".tag":"in_progress"}',
            200,
          );
        }),
      );
      await tester.runAsync(() async {
        await controller.prepareOAuth('dropbox');
        await controller.authorizeOAuth('dropbox');
      });
      final base = invoke;
      invoke = (name, data) async {
        if (name == 'beginStorageClear') {
          server['dropbox'] = {
            ...server['dropbox']!,
            'state': 'clearing',
            'enabled': false,
            'clearOperationId': 'c' * 64,
            'updatedAt': 10,
          };
          return {'operationId': 'c' * 64};
        }
        if (name == 'getEncryptedStorageCredentials') {
          waitingForCredentials = true;
          return credentials.future;
        }
        if (name == 'finishStorageClear') {
          finishes++;
          return {};
        }
        return base(name, data);
      };
      var ended = false;
      final clearing = controller.clearSyncedData(
        'dropbox',
        'request',
        '123456',
        () async {},
      );
      final result = expectLater(
        clearing.whenComplete(() => ended = true),
        throwsA(isA<SyncProviderFailure>()),
      );
      for (var i = 0; i < 30 && !waitingForCredentials; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(waitingForCredentials, true);
      await tester.pump(const Duration(minutes: 4, seconds: 59));
      expect(ended, false);
      await tester.pump(const Duration(seconds: 1));
      await result;
      credentials.complete(records['dropbox']!);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(seconds: 10));
      expect(requests, 0);
      expect(finishes, 0);
      expect(controller.isBusy('dropbox'), false);
      expect(controller.connections['dropbox']!.state, 'clearing');
    },
  );

  testWidgets(
    'a stalled clear drain times out without late provider deletion',
    (tester) async {
      var deletes = 0;
      controller.dispose();
      controller = create(
        client: () => MockClient((_) async {
          deletes++;
          return http.Response(
            '{".tag":"complete","entries":[{".tag":"success"}]}',
            200,
          );
        }),
      );
      await tester.runAsync(() async {
        await controller.prepareOAuth('dropbox');
        await controller.authorizeOAuth('dropbox');
      });
      final base = invoke;
      invoke = (name, data) async {
        if (name == 'beginStorageClear') {
          server['dropbox'] = {
            ...server['dropbox']!,
            'state': 'clearing',
            'enabled': false,
            'clearOperationId': 'c' * 64,
            'updatedAt': 10,
          };
          metadata.add(server);
          return {'operationId': 'c' * 64};
        }
        return base(name, data);
      };
      final stalled = Completer<void>();
      final stages = <StorageClearStage>[];
      var draining = false;
      final clear = controller.clearSyncedData(
        'dropbox',
        'request',
        '123456',
        () {
          draining = true;
          return stalled.future;
        },
        onProgress: stages.add,
      );
      final failure = expectLater(clear, throwsA(isA<SyncProviderFailure>()));
      for (var i = 0; i < 20 && !draining; i++) {
        await tester.pump();
      }
      expect(draining, true);
      await tester.pump(const Duration(seconds: 45));
      await failure;
      expect(controller.isBusy('dropbox'), false);
      expect(controller.connections['dropbox']!.state, 'clearing');
      expect(stages, [StorageClearStage.verifying, StorageClearStage.waiting]);
      stalled.complete();
      await tester.pump();
      expect(deletes, 0);
      expect(calls, isNot(contains('finishStorageClear')));
    },
  );

  test(
    'connection removed during clear drain aborts before provider deletion',
    () async {
      await controller.prepareOAuth('dropbox');
      await controller.authorizeOAuth('dropbox');
      final base = invoke;
      invoke = (name, data) async => name == 'beginStorageClear'
          ? {'operationId': 'c' * 64}
          : base(name, data);
      await expectLater(
        controller.clearSyncedData('dropbox', 'request', '123456', () async {
          metadata.add(server); // Confirm the reload before its later deletion.
          server.clear();
          metadata.add(server);
        }),
        throwsA(
          isA<SyncProviderFailure>().having(
            (e) => e.kind,
            'kind',
            SyncProviderFailureKind.reconnectRequired,
          ),
        ),
      );
      expect(calls, isNot(contains('finishStorageClear')));
    },
  );

  test(
    'duplicate Connect rejects only the second call and preserves consent',
    () async {
      final consent = Completer<Map<String, dynamic>>();
      authorization.consent = () => consent.future;
      await controller.prepareOAuth('dropbox');
      final first = controller.authorizeOAuth('dropbox');
      await expectLater(controller.authorizeOAuth('dropbox'), throwsStateError);
      expect(authorization.cancellations, 0);
      expect(controller.canCancelOAuth('dropbox'), true);
      consent.complete(grant());
      await first;
      expect(
        calls.where((name) => name == 'registerEncryptedStorageConnection'),
        hasLength(1),
      );
      expect(controller.canCancelOAuth('dropbox'), false);
    },
  );
  test('failed registration clears its consumed authorization', () async {
    invoke = (_, _) async => throw FirebaseFunctionsException(
      code: 'permission-denied',
      message: 'Test failure',
    );
    await controller.prepareOAuth('dropbox');
    await expectLater(
      controller.authorizeOAuth('dropbox'),
      throwsA(isA<SyncProviderFailure>()),
    );
    expect(controller.canCancelOAuth('dropbox'), false);
    expect(controller.actions['dropbox'], null);
    expect(await controller.cancelOAuth('dropbox'), true);
  });

  test('pausing disposes prepared authorization resources', () async {
    server['dropbox'] = await connection('dropbox');
    metadata.add(server);
    await controller.prepareOAuth('dropbox');
    await controller.setEnabled('dropbox', false);
    expect(authorization.cancellations, 1);
    expect(controller.canCancelOAuth('dropbox'), false);
  });

  test(
    'interrupted disconnect can finish after recreating the controller',
    () async {
      await controller.prepareOAuth('dropbox');
      await controller.authorizeOAuth('dropbox');
      final base = invoke;
      invoke = (name, data) async {
        if (name == 'disconnectStorageConnection') {
          throw FirebaseFunctionsException(
            code: 'unavailable',
            message: 'Test failure',
          );
        }
        return base(name, data);
      };
      await expectLater(
        controller.disconnect('dropbox'),
        throwsA(isA<SyncProviderFailure>()),
      );
      expect(server['dropbox']!['state'], 'disconnecting');
      controller.dispose();
      controller = create();
      metadata.add(server);
      invoke = base;
      await controller.disconnect('dropbox');
      expect(server['dropbox']!['state'], 'disconnected');
    },
  );

  test('Android device grant stores only encrypted identity and reauthorization preserves the replica', () async {
    Map<String, dynamic> deviceGrant() =>
        {...grant(), 'grant': 'google_device', 'clientId': 'google-device-v1'}
          ..remove('refreshToken');
    authorization.consent = () async => deviceGrant();
    await controller.prepareOAuth('google_drive');
    await controller.authorizeOAuth('google_drive');
    final original = Map<String, dynamic>.of(server['google_drive']!);
    final record = records['google_drive']!;
    final decoded = await cipher.decryptCredentials(
      provider: 'google_drive',
      generation: 1,
      clientId: 'google-device-v1',
      encrypted: record['encryptedCredentials'],
    );
    expect(decoded['accountId'], 'account');
    expect(decoded.containsKey('accessToken'), false);
    expect(decoded.containsKey('refreshToken'), false);
    calls.clear();
    await controller.prepareOAuth('google_drive');
    await controller.authorizeOAuth('google_drive');
    expect(server['google_drive'], original);
    expect(calls, isNot(contains('registerEncryptedStorageConnection')));
    expect(calls, isNot(contains('acquireStorageRefreshLease')));

    authorization.consent = () async => {
      ...deviceGrant(),
      'accountId': 'wrong-account',
    };
    await controller.prepareOAuth('google_drive');
    await expectLater(
      controller.authorizeOAuth('google_drive'),
      throwsA(isA<SyncProviderFailure>()),
    );
    expect(server['google_drive'], original);
  });

  test(
    'legacy device consent upgrades to a shared grant for the same account',
    () async {
      authorization.consent = () async =>
          {...grant(), 'grant': 'google_device', 'clientId': 'google-device-v1'}
            ..remove('refreshToken');
      await controller.prepareOAuth('google_drive');
      await controller.authorizeOAuth('google_drive');
      final originalLibrary = server['google_drive']!['libraryId'];
      authorization.consent = () async => {
        ...grant(),
        'grant': 'oauth_exchange',
      };
      await controller.prepareOAuth('google_drive');
      await controller.authorizeOAuth('google_drive');
      expect(server['google_drive']!['generation'], 2);
      expect(server['google_drive']!['libraryId'], originalLibrary);
      final decoded = await cipher.decryptCredentials(
        provider: 'google_drive',
        generation: 2,
        clientId: 'client',
        encrypted: records['google_drive']!['encryptedCredentials'],
      );
      expect(decoded['grant'], 'oauth_exchange');
      expect(decoded['refreshToken'], isNotEmpty);
    },
  );

  test(
    'a dismissed consent keeps the Drive reconnect warning until a new grant',
    () async {
      await controller.prepareOAuth('google_drive');
      await controller.authorizeOAuth('google_drive');
      final original = Map<String, dynamic>.of(server['google_drive']!);
      final base = invoke;
      invoke = (name, data) async {
        if (name == 'setStorageConnectionEnabled') {
          throw FirebaseFunctionsException(
            code: 'permission-denied',
            message: 'Grant revoked',
          );
        }
        return base(name, data);
      };
      await expectLater(
        controller.setEnabled('google_drive', true),
        throwsA(isA<SyncProviderFailure>()),
      );
      invoke = base;
      authorization.consent = () async =>
          throw const StorageAuthorizationCancelled();
      await controller.prepareOAuth('google_drive');
      expect(await controller.authorizeOAuth('google_drive'), isFalse);
      expect(controller.authorizationError('google_drive'), isNull);
      expect(controller.connections['google_drive']!.isReady, isTrue);
      metadata.add({
        'google_drive': {...original, 'updatedAt': 10},
      });
      expect(
        controller.errors['google_drive'],
        SyncProviderFailureKind.reconnectRequired,
      );
      await controller.prepareOAuth('google_drive');
      metadata.add({
        'google_drive': await connection('google_drive', generation: 2),
      });
      await controller.cancelOAuth('google_drive');
      expect(controller.errors['google_drive'], isNull);
      expect(controller.connections['google_drive']!.generation, 2);
    },
  );

  test('a failed consent attempt does not mark a working grant', () async {
    var time = DateTime(2026);
    controller.dispose();
    controller = create(now: () => time);
    await controller.prepareOAuth('google_drive');
    await controller.authorizeOAuth('google_drive');
    await controller.prepareOAuth('google_drive');
    time = time.add(const Duration(minutes: 11));
    await expectLater(
      controller.authorizeOAuth('google_drive'),
      throwsA(isA<SyncProviderFailure>()),
    );
    expect(
      controller.authorizationError('google_drive'),
      SyncProviderFailureKind.reconnectRequired,
    );
    expect(controller.errors['google_drive'], isNull);
    authorization.consent = () async =>
        throw const StorageAuthorizationCancelled();
    await controller.prepareOAuth('google_drive');
    expect(await controller.authorizeOAuth('google_drive'), isFalse);
    expect(controller.errors['google_drive'], isNull);

    authorization.consent = () async => {...grant(), 'accountId': 'other'};
    await controller.prepareOAuth('google_drive');
    await expectLater(
      controller.authorizeOAuth('google_drive'),
      throwsA(isA<SyncProviderFailure>()),
    );
    expect(controller.errors['google_drive'], isNull);
    expect(
      controller.authorizationError('google_drive'),
      SyncProviderFailureKind.reconnectRequired,
    );
    authorization.consent = () async =>
        throw const StorageAuthorizationCancelled();
    await controller.prepareOAuth('google_drive');
    expect(await controller.authorizeOAuth('google_drive'), isFalse);
    expect(controller.errors['google_drive'], isNull);
    expect(controller.connections['google_drive']!.isReady, isTrue);
  });

  test(
    'a failed disconnect retry preserves reconnect until an action succeeds',
    () async {
      await controller.prepareOAuth('google_drive');
      await controller.authorizeOAuth('google_drive');
      final base = invoke;
      var attempts = 0;
      invoke = (name, data) async {
        if (name == 'beginStorageDisconnect') {
          if (++attempts == 2) throw TimeoutException('offline');
          throw FirebaseFunctionsException(
            code: 'permission-denied',
            message: 'Grant revoked',
          );
        }
        return base(name, data);
      };
      for (final kind in [
        SyncProviderFailureKind.reconnectRequired,
        SyncProviderFailureKind.unavailable,
      ]) {
        await expectLater(
          controller.disconnect('google_drive'),
          throwsA(
            isA<SyncProviderFailure>().having((e) => e.kind, 'kind', kind),
          ),
        );
        expect(
          controller.errors['google_drive'],
          SyncProviderFailureKind.reconnectRequired,
        );
      }
      await controller.setEnabled('google_drive', true);
      expect(controller.errors['google_drive'], isNull);
    },
  );

  test(
    'Google authorization cannot replace a connection changed during consent',
    () async {
      await controller.prepareOAuth('google_drive');
      server['google_drive'] = await connection('google_drive', generation: 2);
      metadata.add(server);
      await expectLater(
        controller.authorizeOAuth('google_drive'),
        throwsA(isA<SyncProviderFailure>()),
      );
      expect(calls, isNot(contains('registerEncryptedStorageConnection')));
      expect(server['google_drive']!['generation'], 2);
      expect(controller.connections['google_drive']!.generation, 2);
      expect(controller.errors['google_drive'], isNull);
    },
  );

  test('direct consent encrypts credentials and account details before registration', () async {
    await controller.prepareOAuth('google_drive');
    expect(calls, isEmpty);
    await controller.authorizeOAuth('google_drive');
    expect(calls, contains('registerEncryptedStorageConnection'));
    expect(calls, isNot(contains('prepareStorageOAuth')));
    final record = records['google_drive']!;
    final decoded = await cipher.decryptCredentials(
      provider: 'google_drive',
      generation: 1,
      clientId: 'client',
      encrypted: record['encryptedCredentials'],
    );
    expect(decoded['refreshToken'], 'private-refresh');
    expect(
      controller.connections['google_drive']!.accountLabel,
      'private@example.com',
    );
    expect(controller.adapters.single.connectionId, 'google_drive:1');
    expect(server['google_drive']!['accountLabel'], '');
  });
  test(
    'closing the Drive tab clears consent without an error and allows retry',
    () async {
      authorization.consent = () async =>
          throw const StorageAuthorizationCancelled();
      await controller.prepareOAuth('google_drive');
      expect(await controller.authorizeOAuth('google_drive'), isFalse);
      expect(controller.actions, isEmpty);
      expect(controller.errors, isEmpty);
      expect(controller.canCancelOAuth('google_drive'), isFalse);
      expect(calls, isEmpty);

      authorization.consent = () async => grant();
      await controller.prepareOAuth('google_drive');
      expect(await controller.authorizeOAuth('google_drive'), isTrue);
      expect(controller.connections['google_drive']!.isReady, isTrue);
    },
  );

  test('cancelling consent never registers a late grant', () async {
    final grantReady = Completer<Map<String, dynamic>>();
    authorization.consent = () => grantReady.future;
    await controller.prepareOAuth('dropbox');
    final pending = controller.authorizeOAuth('dropbox');
    await pumpEventQueue();
    expect(await controller.cancelOAuth('dropbox'), true);
    grantReady.complete(grant());
    expect(await pending, isFalse);
    expect(calls, isEmpty);
    expect(controller.connections, isEmpty);
  });
  test('non-shareable grants are rejected before registration', () async {
    authorization.compatible = false;
    await controller.prepareOAuth('google_drive');
    await expectLater(
      controller.authorizeOAuth('google_drive'),
      throwsA(
        isA<SyncProviderFailure>().having(
          (e) => e.kind,
          'kind',
          SyncProviderFailureKind.sharedSetupRequired,
        ),
      ),
    );
    expect(calls, isEmpty);
    expect(server, isEmpty);
  });
  test('registration that won cancellation is reported as connected', () async {
    final base = invoke;
    final response = Completer<void>();
    final started = Completer<void>();
    invoke = (name, data) async {
      final result = await base(name, data);
      if (name == 'registerEncryptedStorageConnection') {
        started.complete();
        await response.future;
      }
      return result;
    };
    await controller.prepareOAuth('dropbox');
    final pending = controller.authorizeOAuth('dropbox');
    await started.future;
    final cancellation = controller.cancelOAuth('dropbox');
    response.complete();
    await pending;
    expect(await cancellation, false);
    expect(controller.connections['dropbox']!.isReady, true);
  });
  test(
    'account changes discard late consent without backend registration',
    () async {
      final grantReady = Completer<Map<String, dynamic>>();
      authorization.consent = () => grantReady.future;
      await controller.prepareOAuth('google_drive');
      final pending = controller.authorizeOAuth('google_drive');
      final rejected = expectLater(pending, throwsStateError);
      await pumpEventQueue();
      current = false;
      grantReady.complete(grant());
      await rejected;
      expect(calls, isEmpty);
    },
  );
  test('legacy connections require fresh consent and preserve generation on upgrade', () async {
    server['dropbox'] = await connection('dropbox', generation: 4)
      ..remove('credentialVersion');
    metadata.add({...server});
    expect(controller.connections['dropbox']!.state, 'reconnect_required');
    expect(controller.adapters, isEmpty);
    await controller.prepareOAuth('dropbox');
    await controller.authorizeOAuth('dropbox');
    expect(controller.connections['dropbox']!.generation, 5);
    expect(controller.connections['dropbox']!.credentialVersion, 2);
  });
  test(
    'WebDAV probes the supplied root before publishing encrypted credentials',
    () async {
      controller.dispose();
      final dav = WebDavServer()..omitEtags = true;
      controller = create(client: dav.client);
      final access = StorageDavAccess(dav.root, 'user', 'private-refresh');
      await expectLater(
        controller.connectWebDav(access),
        throwsA(isA<SyncProviderFailure>()),
      );
      expect(calls, isEmpty);
      dav.omitEtags = false;
      await controller.connectWebDav(access);
      final decoded = await cipher.decryptCredentials(
        provider: 'webdav',
        generation: 1,
        clientId: '',
        encrypted: records['webdav']!['encryptedCredentials'],
      );
      expect(decoded['server'], dav.root.toString());
      expect(decoded['appPassword'], 'private-refresh');
      expect(controller.connections['webdav']!.isReady, true);
      expect(dav.files, isEmpty);
    },
  );
  test('Nextcloud probes immutable writes before storing only encrypted credentials', () async {
    final access = StorageDavAccess(
      Uri.parse('https://cloud.example'),
      'user',
      'private-refresh',
      davUserId: 'canonical',
    );
    probe = (_) async =>
        throw const SyncProviderFailure(SyncProviderFailureKind.unsupported);
    await expectLater(
      controller.connectNextcloud(access),
      throwsA(isA<SyncProviderFailure>()),
    );
    expect(calls, isEmpty);
    probe = (_) async {};
    await controller.connectNextcloud(access);
    final decoded = await cipher.decryptCredentials(
      provider: 'nextcloud',
      generation: 1,
      clientId: '',
      encrypted: records['nextcloud']!['encryptedCredentials'],
    );
    expect(decoded['appPassword'], 'private-refresh');
    expect(decoded['davUserId'], 'canonical');
  });
  test(
    'shared radio selection retires the previous provider immediately',
    () async {
      final selections = StreamController<FirebaseSyncSelection>.broadcast(
        sync: true,
      );
      final preference = FirebaseSyncPreference(
        currentUid: () => 'user',
        watch: (_) => selections.stream,
        write: (_, _) async => throw StateError('Unexpected'),
      );
      preference.bind('user');
      controller.dispose();
      controller = create(preference: preference);
      addTearDown(() async {
        preference.dispose();
        await selections.close();
      });
      server['google_drive'] = await connection('google_drive');
      server['dropbox'] = await connection('dropbox');
      metadata.add({...server});
      expect(controller.adapters, isEmpty);
      selections.add(
        const FirebaseSyncSelection(
          false,
          provider: 'google_drive',
          confirmed: true,
          revision: 1,
        ),
      );
      final old = controller.adapters.single;
      selections.add(
        const FirebaseSyncSelection(
          false,
          provider: 'dropbox',
          confirmed: true,
          revision: 2,
        ),
      );
      expect(controller.adapters.single.connectionId, 'dropbox:1');
      await expectLater(old.changes(null), throwsStateError);
      selections.add(
        const FirebaseSyncSelection(true, confirmed: true, revision: 3),
      );
      expect(controller.adapters, isEmpty);
    },
  );
  test(
    'failed pause remains locally stopped until explicit successful enable',
    () async {
      server['dropbox'] = await connection('dropbox');
      metadata.add({...server});
      final base = invoke;
      invoke = (_, _) async => throw FirebaseFunctionsException(
        code: 'unavailable',
        message: 'offline',
      );
      await expectLater(
        controller.setEnabled('dropbox', false),
        throwsA(isA<SyncProviderFailure>()),
      );
      expect(controller.adapters, isEmpty);
      metadata.add({...server});
      expect(controller.adapters, isEmpty);
      invoke = base;
      await controller.setEnabled('dropbox', true);
      expect(controller.adapters, hasLength(1));
    },
  );
  test('disconnect stops adapters and reports provider revocation failure honestly', () async {
    await controller.prepareOAuth('dropbox');
    await controller.authorizeOAuth('dropbox');
    authorization.revoked = false;
    expect(await controller.disconnect('dropbox'), false);
    expect(controller.adapters, isEmpty);
    expect(controller.connections['dropbox']!.state, 'disconnected');
    expect(
      calls,
      containsAllInOrder([
        'beginStorageDisconnect',
        'disconnectStorageConnection',
      ]),
    );
  });
  test(
    'wrong library and out-of-order metadata cannot start a provider',
    () async {
      server['dropbox'] = {
        ...await connection('dropbox'),
        'libraryId': 'a' * 64,
      };
      metadata.add({...server});
      expect(controller.needsKeyRecovery('dropbox'), true);
      expect(controller.adapters, isEmpty);
      server['dropbox'] = await connection('dropbox', generation: 3);
      metadata.add({...server});
      final old = controller.adapters.single;
      metadata.add({'dropbox': await connection('dropbox', generation: 2)});
      expect(controller.adapters.single, same(old));
      metadata.add({
        'dropbox': {'invalid': true},
      });
      expect(controller.adapters, isEmpty);
    },
  );
}
