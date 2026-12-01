// Run through tool/storage_clear_e2e.cjs inside a demo Firestore emulator.
// Real UI/controller/crypto/provider transports and backend transactions;
// synthetic provider endpoints, email and identity, with an idle sync engine.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:better_keep/l10n/app_localizations.dart';
import 'package:better_keep/pages/settings/storage_clear_dialog.dart';
import 'package:better_keep/services/external_sync/library_sync_session.dart';
import 'package:better_keep/services/external_sync/storage_connection_controller.dart';
import 'package:better_keep/services/external_sync/sync_cipher.dart';
import 'package:better_keep/services/external_sync/sync_replica_engine.dart';
import 'package:better_keep/services/external_sync/sync_scheduler.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';

import 'package:better_keep/services/external_sync/storage_authorization.dart';

const _port = int.fromEnvironment('STORAGE_CLEAR_TEST_PORT');
Uri _url(String path) => Uri.http('127.0.0.1:$_port', path);

Future<dynamic> _request(String path, [Map<String, dynamic>? data]) async {
  final response = data == null
      ? await http.get(_url(path))
      : await http.post(
          _url(path),
          headers: {'content-type': 'application/json'},
          body: jsonEncode(data),
        );
  final value = jsonDecode(response.body);
  if (response.statusCode != 200) {
    throw FirebaseFunctionsException(
      code: value['error'] as String,
      message: 'Synthetic test response',
      details: value['details'],
    );
  }
  return value;
}

class _SyntheticAuthorization extends StorageAuthorizationClient {
  @override
  Future<bool> supports(
    String provider,
    Map<String, dynamic> credentials,
  ) async => true;
}

class _LocalProviderClient extends http.BaseClient {
  final _client = http.Client();
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    // No request can escape to a real provider, even if the test is misconfigured.
    expect(request.url.scheme, 'https');
    expect(
      request.url.host,
      isIn(['www.googleapis.com', 'api.dropboxapi.com', 'dav.example.invalid']),
    );
    final body = await request.finalize().bytesToString();
    final response = await _client.post(
      _url('/provider'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'url': request.url.toString(),
        'method': request.method,
        'headers': request.headers,
        'body': body,
      }),
    );
    expect(response.statusCode, 200);
    final result = jsonDecode(response.body) as Map;
    return http.StreamedResponse(
      Stream.value(utf8.encode(result['body'] as String)),
      result['status'] as int,
      headers: Map<String, String>.from(result['headers'] as Map? ?? {}),
    );
  }

  @override
  void close() => _client.close();
}

class _IdleEngine implements SyncReplicaEngine {
  @override
  Future<void> waitForIdle({String? connectionId}) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Session extends ChangeNotifier implements LibrarySyncSession {
  _Session(this.connections);
  @override
  final StorageConnectionController connections;
  @override
  final engine = _IdleEngine();
  @override
  final scheduler = SyncScheduler(sync: (_) async {}, isCurrent: () => true);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  @override
  void dispose() {
    connections.dispose();
    scheduler.dispose();
    super.dispose();
  }
}

Future<void> _waitFor(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (finder.evaluate().isEmpty && DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(finder, findsOneWidget);
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final (provider, mode) in [
    ('google_drive', 'partial'),
    ('dropbox', 'lostBegin'),
    ('webdav', 'lostFinishOffline'),
    ('nextcloud', 'missingResume'),
  ]) {
    testWidgets('$provider cleanup through UI, backend and provider ($mode)', (
      tester,
    ) async {
      expect(_port, greaterThan(0));
      final cipher = await SyncCipher.create(
        'cleanup-e2e',
        Uint8List.fromList(List.generate(32, (i) => i + 1)),
      );
      final capability = SyncCipher.newCapability();
      final isDav = provider == 'webdav' || provider == 'nextcloud';
      final clientId = isDav ? '' : 'synthetic-client';
      await _request('/seed', {
        'provider': provider,
        'mode': mode,
        'library': cipher.libraryId,
      });
      Future<dynamic> call(String name, Map<String, dynamic> data) =>
          _request('/call/$name', data);
      await call('registerEncryptedStorageConnection', {
        'provider': provider,
        'deviceId': 'device',
        'capability': capability,
        'generation': 1,
        'libraryId': cipher.libraryId,
        'clientId': clientId,
        'encryptedCapability': await cipher.encryptCapability(
          provider,
          capability,
        ),
        'encryptedCredentials': await cipher.encryptCredentials(
          provider: provider,
          generation: 1,
          clientId: clientId,
          credentials: isDav
              ? {
                  'type': 'app_password',
                  'server': 'https://dav.example.invalid',
                  'username': 'test',
                  'appPassword': 'synthetic',
                }
              : {
                  'type': 'oauth',
                  'clientId': clientId,
                  'accessToken': 'synthetic-access',
                  'expiresAt': DateTime.now()
                      .add(const Duration(hours: 1))
                      .millisecondsSinceEpoch,
                },
        ),
      });
      final metadata =
          StreamController<Map<String, Map<String, dynamic>>>.broadcast(
            sync: true,
          );
      final authorization = _SyntheticAuthorization();
      _Session create() => _Session(
        StorageConnectionController(
          cipher: cipher,
          deviceId: 'device',
          isCurrent: () => true,
          call: call,
          readConnection: (provider) async => Map<String, dynamic>.from(
            await _request('/metadata/$provider') as Map,
          ),
          metadata: metadata.stream,
          launchAuthorization: (_) async => false,
          authorization: authorization,
          createClient: _LocalProviderClient.new,
        ),
      );
      var session = create();
      Future<void> reload() async => metadata.add({
        provider: Map<String, dynamic>.from(
          await _request('/metadata/$provider') as Map,
        ),
      });
      await reload();
      Future<void> mount() async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Builder(
                builder: (context) => Center(
                  child: FilledButton(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) => StorageClearDialog(
                        session: session,
                        provider: provider,
                      ),
                    ),
                    child: const Text('Open cleanup'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open cleanup'));
        await tester.pumpAndSettle();
      }

      try {
        await mount();
        await tester.tap(find.text('Send code'));
        await _waitFor(tester, find.byType(TextField));
        final stats = await _request('/stats') as Map;
        final code = stats['otp'] as String;
        // A rejected code must never reach provider deletion.
        await tester.enterText(
          find.byType(TextField),
          code == '000000' ? '111111' : '000000',
        );
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
        await _waitFor(
          tester,
          find.textContaining('Could not verify the code'),
        );
        expect((await _request('/stats'))['deletes'], 0);
        await tester.enterText(find.byType(TextField), code);
        await tester.pump();
        final elapsed = Stopwatch()..start();
        await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
        if (mode == 'partial' || mode == 'lostBegin') {
          await _waitFor(tester, find.widgetWithText(FilledButton, 'Retry'));
          expect(find.text('Send code'), findsNothing);
          expect(find.byType(TextField), findsNothing);
          if (mode == 'partial') {
            expect(
              (await _request('/stats'))['remaining'],
              54,
            ); // 51 objects + 3 index pages.
          }
          final pending = session.connections.connections[provider]!;
          // Another approved device cannot reuse the original device's OTP.
          await expectLater(
            call('resumeStorageClear', {
              'provider': provider,
              'deviceId': 'other',
              'capability': capability,
              'operationId': pending.clearOperationId,
            }),
            throwsA(
              isA<FirebaseFunctionsException>().having(
                (e) => e.code,
                'code',
                'permission-denied',
              ),
            ),
          );
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          await tester.pumpWidget(const SizedBox.shrink());
          session.dispose();
          session =
              create(); // All controller state is rebuilt from server metadata.
          await reload();
          await mount();
          expect(find.text('Send code'), findsNothing);
          await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
        }
        if (mode == 'lostFinishOffline') {
          await _waitFor(tester, find.widgetWithText(FilledButton, 'Retry'));
          expect(find.text('Send code'), findsNothing);
          expect((await _request('/stats'))['remaining'], 0);
          await _request('/restore-metadata', {});
          // Deliver completion while the original Retry button is still open.
          await reload();
          await tester.pump();
          await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
        }
        if (mode == 'missingResume') {
          await _waitFor(tester, find.widgetWithText(FilledButton, 'Retry'));
          await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
          await tester.pump();
          await _waitFor(tester, find.widgetWithText(FilledButton, 'Retry'));
          expect(find.text('Send code'), findsNothing);
          final beforeFallback = await _request('/stats') as Map;
          expect(beforeFallback['deletes'], 0);
          expect(
            (beforeFallback['calls'] as List)
                .where((n) => n == 'requestStorageClearOtp')
                .length,
            1,
          );
          await tester.tap(find.text('Use a new code'));
          await tester.pumpAndSettle();
          // The lost begin response cannot prove the challenge was consumed.
          expect(
            tester
                .widget<FilledButton>(
                  find.descendant(
                    of: find.byType(StorageClearDialog),
                    matching: find.byType(FilledButton),
                  ),
                )
                .onPressed,
            isNull,
          );
          expect(find.textContaining('Resend code in'), findsOneWidget);
          await _waitFor(
            tester,
            find.widgetWithText(FilledButton, 'Send code'),
            timeout: const Duration(seconds: 65),
          );
          await tester.tap(find.text('Send code'));
          await _waitFor(tester, find.byType(TextField));
          final newCode = (await _request('/stats'))['otp'] as String;
          await tester.enterText(find.byType(TextField), newCode);
          await tester.pump();
          await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
        }
        await _waitFor(tester, find.text('Open cleanup').hitTestable());
        // Wait for the route to finish closing, not just the underlying button.
        await tester.pumpAndSettle();
        expect(find.byType(StorageClearDialog), findsNothing);
        elapsed.stop();
        final finalStats = await _request('/stats') as Map;
        expect(finalStats['remaining'], 0);
        expect(finalStats['foreign'], true);
        final calls = (finalStats['calls'] as List).cast<String>();
        final otpCount = mode == 'missingResume' ? 2 : 1;
        expect(
          calls.where((n) => n == 'requestStorageClearOtp').length,
          otpCount,
        );
        expect(
          calls.where((n) => n == 'beginStorageClear').length,
          otpCount + 1,
        ); // One rejected code, then one accepted begin per OTP.
        expect(calls.where((n) => n == 'finishStorageClear').length, 1);
        if (mode == 'partial') expect(finalStats['batches'], [100, 100, 51, 3]);
        if (provider == 'dropbox') expect(finalStats['polls'], 2);
        final connection = session.connections.connections[provider]!;
        expect(connection.state, 'ready');
        expect(connection.enabled, false);
        expect(connection.storageEpoch, isNotEmpty);
        debugPrint(
          'VERIFIED $provider: $otpCount OTP(s), ${finalStats['deletes']} test files cleared, '
          'foreign library preserved, sync off; ${elapsed.elapsedMilliseconds} ms with synthetic HTTP',
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        session.dispose();
        authorization.dispose();
        await metadata.close();
        cipher.dispose();
        await tester.binding.setSurfaceSize(null);
      }
    });
  }
}
