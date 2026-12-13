import 'package:better_keep/services/cloud_session_recovery.dart';

import 'dart:async';

import 'package:better_keep/services/external_sync/storage_usage.dart';

import 'dart:convert';

import 'package:better_keep/services/monetization/entitlements.dart';

import 'package:better_keep/l10n/app_localizations.dart';
import 'package:better_keep/components/sync_provider_tile.dart';
import 'package:better_keep/pages/settings/storage_sync_page.dart';
import 'package:better_keep/services/external_sync/external_sync_service.dart';
import 'package:better_keep/services/external_sync/library_sync_session.dart';
import 'package:better_keep/services/external_sync/storage_connection.dart';
import 'package:better_keep/services/external_sync/storage_connection_controller.dart';
import 'package:better_keep/services/external_sync/storage_credential_broker.dart';
import 'package:better_keep/services/external_sync/sync_provider_adapter.dart';
import 'package:better_keep/services/external_sync/sync_scheduler.dart';
import 'package:better_keep/services/external_sync/sync_status_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:better_keep/services/firebase_sync_preference.dart';
import 'package:better_keep/services/external_sync/nextcloud_login_flow.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late _Service service;
  late ValueNotifier<Entitlements> entitlements;
  late _Connections connections;
  late FirebaseSyncPreference selection;
  late List<String> selectionWrites;
  Completer<void>? selectionGate;
  setUp(() {
    selectionGate = null;
    selectionWrites = [];
    entitlements = ValueNotifier(Entitlements.pro);
    connections = _Connections();
    var revision = 1;
    var downloads = true;
    selection = FirebaseSyncPreference(
      entitlements: entitlements,
      currentUid: () => 'owner',
      watch: (_) =>
          Stream.value(const FirebaseSyncSelection(true, confirmed: true)),
      write: (_, enabled) async =>
          FirebaseSyncSelection(enabled, confirmed: true, revision: ++revision),
      writeProvider: (_, provider) async {
        selectionWrites.add(provider);
        await selectionGate?.future;
        if (provider != 'none') downloads = provider == 'firebase';
        return FirebaseSyncSelection(
          provider == 'firebase',
          provider: provider,
          firebaseDownloads: downloads,
          confirmed: true,
          revision: ++revision,
        );
      },
      enableFirebaseDownloads: (_) async {
        selectionWrites.add('downloads');
        downloads = true;
        return FirebaseSyncSelection(
          false,
          provider: 'none',
          confirmed: true,
          revision: ++revision,
          firebaseDownloads: true,
        );
      },
    );
    selection.bind('owner');
    service = _Service(_Session(connections));
    connections.addListener(service.notifyListeners);
  });
  tearDown(() {
    selection.dispose();
    entitlements.dispose();
    connections.dispose();
    service.dispose();
  });
  Future<void> mount(
    WidgetTester tester, {
    double textScale = 1,
    EdgeInsets viewInsets = EdgeInsets.zero,
    Locale? locale,
    FirebaseSyncPreference? preference,
  }) {
    connections.now = tester.binding.clock.now;
    return tester.pumpWidget(
      MaterialApp(
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            viewInsets: viewInsets,
          ),
          child: child!,
        ),
        home: StorageSyncPage(
          service: service,
          firebasePreference: preference ?? selection,
        ),
      ),
    );
  }

  Finder card(String provider) => find.byKey(ValueKey('storage-$provider'));
  for (final waitingForSession in [true, false]) {
    testWidgets(
      'providers stay visible while loading (session=$waitingForSession)',
      (tester) async {
        final session = service.session;
        service.initializing = waitingForSession;
        if (waitingForSession) service.session = null;
        connections.hasMetadata = false;
        await tester.binding.setSurfaceSize(const Size(800, 1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await mount(tester);
        await tester.pump();
        for (final provider in StorageConnectionController.providers) {
          expect(card(provider), findsOneWidget);
          expect(
            find.descendant(
              of: card(provider),
              matching: find.text('Loading...'),
            ),
            findsOneWidget,
          );
          await tester.tap(card(provider));
        }
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text('Account and encryption'), findsNothing);
        expect(connections.calls, isEmpty);

        service.session = session;
        service.initializing = false;
        connections.hasMetadata = true;
        service.notifyListeners();
        await tester.pumpAndSettle();
        expect(find.text('Loading...'), findsNothing);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        expect(card('google_drive'), findsOneWidget);
        expect(card('webdav'), findsOneWidget);
      },
    );
  }
  testWidgets('shared settings entry follows provider name and icon changes', (
    tester,
  ) async {
    var opened = false;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SyncProviderTile(
            preference: selection,
            onTap: () => opened = true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Sync provider'), findsOneWidget);
    expect(find.text('Better Keep cloud'), findsOneWidget);
    expect(find.byIcon(Icons.cloud_outlined), findsOneWidget);
    for (final entry in syncProviderOptions.entries) {
      await selection.selectProvider(entry.key);
      await tester.pumpAndSettle();
      expect(find.text(entry.value.name), findsOneWidget);
      expect(find.byIcon(entry.value.icon), findsOneWidget);
      expect(find.byIcon(Icons.cloud_outlined), findsNothing);
    }
    await selection.selectProvider('none');
    await tester.pumpAndSettle();
    expect(find.text('Sync off'), findsOneWidget);
    expect(find.byIcon(Icons.cloud_off_outlined), findsOneWidget);
    await tester.tap(find.byType(ListTile));
    expect(opened, true);
  });
  testWidgets(
    'Lite updates the account entry and disables the built-in radio',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SyncProviderTile(preference: selection, onTap: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Better Keep cloud'), findsOneWidget);
      entitlements.value = Entitlements.lite;
      await tester.pumpAndSettle();
      expect(find.text('Sync off'), findsOneWidget);
      expect(find.byIcon(Icons.cloud_off_outlined), findsOneWidget);

      await mount(tester);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<RadioGroup<String>>(find.byType(RadioGroup<String>))
            .groupValue,
        'none',
      );
      final cloudRadio = find.descendant(
        of: card('firebase'),
        matching: find.byType(Radio<String>),
      );
      expect(tester.widget<Radio<String>>(cloudRadio).enabled, false);
      await tester.tap(card('firebase'));
      await tester.pumpAndSettle();
      expect(selection.selectedProvider, 'none');
      expect(selection.allowsSync('owner'), false);
    },
  );

  testWidgets(
    'Lite can explicitly restore downloads without enabling built-in uploads',
    (tester) async {
      await mount(tester);
      await tester.pumpAndSettle();
      await selection.selectProvider('dropbox');
      await selection.selectProvider('none');
      entitlements.value = Entitlements.lite;
      await tester.pumpAndSettle();
      expect(find.text('Uploads and downloads paused'), findsOneWidget);
      selectionWrites.clear();
      await tester.tap(card('firebase'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Download notes from Better Keep cloud. Uploads will stay paused.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(selectionWrites, isEmpty);
      expect(selection.allowsDownload('owner'), false);
      await tester.tap(card('firebase'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Download'));
      await tester.pumpAndSettle();
      expect(selectionWrites, ['downloads']);
      expect(selection.selectedProvider, 'none');
      expect(selection.allowsSync('owner'), false);
      expect(selection.allowsDownload('owner'), true);
      expect(find.text('Uploads paused · Downloads on'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'malformed settings can be repaired through an explicit card choice',
    (tester) async {
      String? written;
      final invalid = FirebaseSyncPreference(
        currentUid: () => 'owner',
        watch: (_) => Stream.error(const FormatException('Invalid selection')),
        write: (_, _) async => throw StateError('Unexpected fallback'),
        writeProvider: (_, provider) async {
          written = provider;
          return FirebaseSyncSelection(
            false,
            provider: provider,
            confirmed: true,
            firebaseDownloads: false,
            revision: 1,
          );
        },
      );
      addTearDown(invalid.dispose);
      invalid.bind('owner');
      await mount(tester, preference: invalid);
      await tester.pumpAndSettle();
      expect(invalid.failed, true);
      await tester.ensureVisible(card('none'));
      await tester.tap(card('none'));
      await tester.pumpAndSettle();
      expect(written, 'none');
      expect(invalid.failed, false);
      expect(invalid.allowsDownload('owner'), false);
      expect(invalid.allowsSync('owner'), false);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'selected connected card stays compact and does not restart sync',
    (tester) async {
      connections.values['dropbox'] = _connection('dropbox');
      await mount(tester);
      await tester.pumpAndSettle();
      await selection.selectProvider('dropbox');
      await tester.pumpAndSettle();
      selectionWrites.clear();
      final title = find.descendant(
        of: card('dropbox'),
        matching: find.text('Dropbox'),
      );
      expect(
        tester.getTopLeft(title).dy - tester.getTopLeft(card('dropbox')).dy,
        lessThanOrEqualTo(24),
      );
      await tester.ensureVisible(title);
      await tester.tap(title);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: card('dropbox'),
          matching: find.byType(Radio<String>),
        ),
      );
      await tester.pumpAndSettle();
      expect(selectionWrites, isEmpty);
      expect(connections.calls, isEmpty);
      expect(selection.selectedProvider, 'dropbox');
      expect(tester.takeException(), isNull);
    },
  );

  Future<void> menu(WidgetTester tester, String provider, String action) async {
    final target = find.byKey(ValueKey('storage-menu-$provider'));
    await tester.scrollUntilVisible(target, 180);
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
    await tester.tap(find.text(action).last);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'external cards say Free and full storage has actionable feedback',
    (tester) async {
      connections.values['dropbox'] = _connection('dropbox');
      (service.session!.scheduler as _Scheduler).progress['dropbox:1'] =
          const SyncConnectionProgress(
            failure: SyncProviderFailureKind.quotaExceeded,
          );
      await mount(tester);
      await tester.pumpAndSettle();
      expect(find.textContaining('Not connected · Free'), findsNWidgets(3));
      expect(
        find.textContaining('Storage full. Sync is paused'),
        findsOneWidget,
      );
      expect(find.textContaining('Uploads require Pro'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('connected cards replace the price label with account capacity', (
    tester,
  ) async {
    connections.values['dropbox'] = _connection('dropbox');
    connections.usage = const StorageUsage(
      freeBytes: 8200000000,
      totalBytes: 15000000000,
    );
    await mount(tester);
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: card('dropbox'),
        matching: find.textContaining(' · Free'),
      ),
      findsNothing,
    );
    expect(find.text('6.8 GB used of 15 GB'), findsOneWidget);
    expect(find.text('Not connected · Free'), findsNWidgets(3));
  });

  testWidgets('clearing requires email code and confirmation before deletion', (
    tester,
  ) async {
    connections.values['dropbox'] = _connection('dropbox');
    await mount(tester);
    await tester.pumpAndSettle();
    await menu(tester, 'dropbox', 'Clear synced data');
    expect(
      find.textContaining('provider-only data will be lost'),
      findsOneWidget,
    );
    expect(connections.calls, isEmpty);
    await tester.tap(find.text('Send code'));
    await tester.pumpAndSettle();
    expect(connections.calls, ['clear-code:dropbox']);
    await tester.enterText(find.byType(TextField), '123456');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
    await tester.pumpAndSettle();
    expect(connections.calls, ['clear-code:dropbox', 'clear:dropbox']);
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      find.textContaining('Synced copies cleared from this provider.'),
      findsOneWidget,
    );
  });

  testWidgets(
    'clear progress is visible and cleanup failures do not blame the code',
    (tester) async {
      connections.values['dropbox'] = _connection('dropbox', enabled: false);
      connections.values['google_drive'] = _connection('google_drive');
      connections.clearGate = Completer<void>();
      connections.failClear = true;
      await tester.binding.setSurfaceSize(const Size(320, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await mount(tester, textScale: 1.8);
      await tester.pumpAndSettle();
      await menu(tester, 'dropbox', 'Clear synced data');
      expect(
        find.textContaining('Other providers are not affected.'),
        findsOneWidget,
      );
      expect(find.textContaining('turn sync off'), findsNothing);
      await tester.tap(find.text('Send code'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '123456');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
      await tester.pump();
      expect(find.text('Clearing synced data…'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('Keep the app open'), findsOneWidget);
      expect(tester.takeException(), isNull);
      connections.clearGate!.complete();
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Clearing did not finish. Retry to continue.'),
        findsOneWidget,
      );
      expect(find.textContaining('Could not verify the code'), findsNothing);
      expect(find.text('Send code'), findsNothing);
      expect(find.byType(TextField), findsNothing);
      expect(connections.values['google_drive']!.enabled, true);
      connections.failClear = false;
      await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
      await tester.pumpAndSettle();
      expect(connections.calls, [
        'clear-code:dropbox',
        'clear:dropbox',
        'resume:dropbox',
      ]);
      expect(find.byType(AlertDialog), findsNothing);
      await tester.pumpAndSettle();
    },
  );

  for (final remoteClear in [false, true]) {
    testWidgets(
      'rejected retry code stays on verification (remote clear=$remoteClear)',
      (tester) async {
        connections.values['dropbox'] = _connection(
          'dropbox',
          enabled: false,
          state: 'clearing',
        );
        connections.rejectClearCode = true;
        connections.verificationGate = Completer<void>();
        connections.rejectResume = true;
        await mount(tester);
        await tester.pumpAndSettle();
        await menu(tester, 'dropbox', 'Clear synced data');
        await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Send code'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '123456');
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
        await tester.pump();
        if (remoteClear) {
          connections.values['dropbox'] = _connection(
            'dropbox',
            state: 'clearing',
            clearOperationId: 'another-device-operation',
          );
          connections.notifyListeners();
        }
        connections.verificationGate!.complete();
        await tester.pumpAndSettle();
        expect(
          find.textContaining('Could not verify the code'),
          findsOneWidget,
        );
        expect(find.textContaining('Clearing did not finish'), findsNothing);
        expect(find.byType(TextField), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
      },
    );
  }

  testWidgets('late completion metadata keeps the visible Retry actionable', (
    tester,
  ) async {
    connections.values['dropbox'] = _connection(
      'dropbox',
      enabled: false,
      state: 'clearing',
    );
    await mount(tester);
    await tester.pumpAndSettle();
    await menu(tester, 'dropbox', 'Clear synced data');
    connections.values['dropbox'] = _connection('dropbox');
    connections.notifyListeners();
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
    await tester.pumpAndSettle();
    expect(connections.calls, ['resume:dropbox']);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('remote cleanup does not replace a code already being entered', (
    tester,
  ) async {
    connections.values['dropbox'] = _connection('dropbox');
    await mount(tester);
    await tester.pumpAndSettle();
    await menu(tester, 'dropbox', 'Clear synced data');
    await tester.tap(find.text('Send code'));
    await tester.pumpAndSettle();
    connections.values['dropbox'] = _connection(
      'dropbox',
      enabled: false,
      state: 'clearing',
    );
    connections.notifyListeners();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(TextField), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Retry'), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'verification throttling explains waiting and keeps Cancel wording',
    (tester) async {
      connections.values['dropbox'] = _connection('dropbox');
      connections.verificationGate = Completer<void>();
      connections.rateLimitVerification = true;
      await mount(tester);
      await tester.pumpAndSettle();
      await menu(tester, 'dropbox', 'Clear synced data');
      await tester.tap(find.text('Send code'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '123456');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
      await tester.pump();
      expect(find.widgetWithText(TextButton, 'Close'), findsNothing);
      final cancel = find.widgetWithText(TextButton, 'Cancel');
      expect(tester.widget<TextButton>(cancel).onPressed, isNull);
      connections.verificationGate!.complete();
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(tester.element(cancel))!;
      expect(find.text(l10n.externalSyncClearRateLimited), findsOneWidget);
      expect(find.textContaining('stays paused'), findsNothing);
      expect(connections.values['dropbox']!.state, 'ready');
      expect(find.textContaining('Could not verify the code'), findsNothing);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'ambiguous resume keeps Retry and allows explicit new-code fallback',
    (tester) async {
      connections.values['dropbox'] = _connection('dropbox', state: 'clearing');
      connections.uncertainResume = true;
      await tester.binding.setSurfaceSize(const Size(320, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await mount(tester, textScale: 1.8);
      await tester.pumpAndSettle();
      await menu(tester, 'dropbox', 'Clear synced data');
      expect(find.text('Use a new code'), findsNothing);
      await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(FilledButton, 'Retry'), findsOneWidget);
      expect(find.text('Send code'), findsNothing);
      expect(find.textContaining('Could not verify the code'), findsNothing);
      expect(connections.calls, ['resume:dropbox']);
      await tester.ensureVisible(find.text('Use a new code'));
      await tester.pumpAndSettle();
      expect(find.text('Use a new code').hitTestable(), findsOneWidget);
      await tester.tap(find.text('Use a new code'));
      await tester.pumpAndSettle();
      expect(find.text('Send code'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Retry'), findsNothing);
      expect(connections.calls, [
        'resume:dropbox',
      ]); // No automatic OTP or deletion.
      await tester.tap(find.text('Send code'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '123456');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(connections.calls, [
        'resume:dropbox',
        'clear-code:dropbox',
        'clear:dropbox',
      ]);
      expect(tester.takeException(), isNull);
    },
  );

  for (final accepted in [false, true]) {
    testWidgets(
      'new-code fallback respects challenge consumption (accepted=$accepted)',
      (tester) async {
        connections.values['dropbox'] = _connection('dropbox');
        connections.uncertainClearCode = !accepted;
        connections.failClear = accepted;
        await mount(tester);
        await tester.pumpAndSettle();
        await menu(tester, 'dropbox', 'Clear synced data');
        await tester.tap(find.text('Send code'));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 20));
        await tester.enterText(find.byType(TextField), '123456');
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
        await tester.pumpAndSettle();
        if (accepted) {
          // A provider cleanup failure needs Retry, not another OTP choice.
          expect(find.text('Use a new code'), findsNothing);
          connections.uncertainResume = true;
          await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text('Use a new code'));
        await tester.pumpAndSettle();
        expect(connections.calls, [
          'clear-code:dropbox',
          'clear:dropbox',
          if (accepted) 'resume:dropbox',
        ]);
        if (!accepted) {
          expect(
            tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
            isNull,
          );
          expect(find.textContaining('Resend code in'), findsOneWidget);
          await tester.pump(const Duration(seconds: 25));
          expect(
            tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
            isNull,
          );
          // The original cooldown expires; choosing fallback must not restart it.
          await tester.pump(const Duration(seconds: 16));
        }
        await tester.tap(find.text('Send code'));
        await tester.pumpAndSettle();
        expect(connections.calls, [
          'clear-code:dropbox',
          'clear:dropbox',
          if (accepted) 'resume:dropbox',
          'clear-code:dropbox',
        ]);
        expect(find.byType(TextField), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
      },
    );
  }

  for (final afterResumeDenial in [false, true]) {
    testWidgets(
      'unconfirmed verification offers Retry (after resume denial=$afterResumeDenial)',
      (tester) async {
        connections.values['dropbox'] = _connection(
          'dropbox',
          state: afterResumeDenial ? 'clearing' : 'ready',
        );
        connections.uncertainClearCode = true;
        connections.rejectResume = afterResumeDenial;
        await mount(tester);
        await tester.pumpAndSettle();
        await menu(tester, 'dropbox', 'Clear synced data');
        if (afterResumeDenial) {
          await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
          await tester.pumpAndSettle();
          expect(
            find.text('This cleanup needs a new verification code.'),
            findsOneWidget,
          );
        }
        await tester.tap(find.text('Send code'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '123456');
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
        await tester.pumpAndSettle();
        expect(
          find.textContaining('Clearing did not finish. Retry to continue.'),
          findsOneWidget,
        );
        expect(find.textContaining('Could not verify the code'), findsNothing);
        expect(find.text('Send code'), findsNothing);
        expect(find.byType(TextField), findsNothing);
        expect(find.widgetWithText(FilledButton, 'Retry'), findsOneWidget);
        connections.rejectResume = false;
        await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(connections.calls, [
          if (afterResumeDenial) 'resume:dropbox',
          'clear-code:dropbox',
          'clear:dropbox',
          'resume:dropbox',
        ]);
      },
    );
  }

  for (final fails in [false, true]) {
    testWidgets(
      'dismissed cleanup cannot close a later dialog (failure=$fails)',
      (tester) async {
        connections.values['dropbox'] = _connection('dropbox');
        connections.values['google_drive'] = _connection('google_drive');
        connections.clearGate = Completer<void>();
        connections.failClear = fails;
        await mount(tester);
        await tester.pumpAndSettle();
        await menu(tester, 'dropbox', 'Clear synced data');
        await tester.tap(find.text('Send code'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '123456');
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
        await tester.pump();
        expect(find.textContaining('close this dialog'), findsOneWidget);
        await tester.tap(find.widgetWithText(TextButton, 'Close'));
        if (!fails) connections.clearGate!.complete();
        await tester.pumpAndSettle();
        expect(find.byType(StorageSyncPage), findsOneWidget);
        expect(find.byType(AlertDialog), findsNothing);
        await menu(tester, 'google_drive', 'Sync details');
        if (fails) connections.clearGate!.complete();
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('Google Drive'),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
      },
    );
  }

  testWidgets(
    'cleanup completion removes only its dialog when another route covers it',
    (tester) async {
      connections.values['dropbox'] = _connection('dropbox');
      connections.clearGate = Completer<void>();
      await mount(tester);
      await tester.pumpAndSettle();
      await menu(tester, 'dropbox', 'Clear synced data');
      await tester.tap(find.text('Send code'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '123456');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
      await tester.pump();
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Another screen')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      connections.clearGate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Another screen'), findsOneWidget);
      expect(find.byType(AlertDialog, skipOffstage: false), findsNothing);
      navigator.pop();
      await tester.pumpAndSettle();
      expect(find.byType(StorageSyncPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (busy, failure) in [
    (false, SyncProviderFailureKind.unavailable),
    (true, SyncProviderFailureKind.unavailable),
    (false, SyncProviderFailureKind.rateLimited),
  ]) {
    testWidgets('details prioritizes cleanup (busy=$busy, failure=$failure)', (
      tester,
    ) async {
      connections.values['dropbox'] = _connection(
        'dropbox',
        enabled: false,
        state: 'clearing',
      );
      connections.failures['dropbox'] = failure;
      (service.session!.scheduler as _Scheduler).progress['dropbox:1'] =
          SyncConnectionProgress(
            pendingLocalChanges: true,
            retryAt: DateTime.now().add(const Duration(minutes: 1)),
          );
      if (busy) {
        connections.states['dropbox'] = StorageConnectionAction.clearing;
      }
      await mount(tester);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: card('dropbox'),
          matching: find.text(
            busy
                ? 'Clearing synced data…'
                : 'Clearing unfinished · Tap to retry',
          ),
        ),
        findsOneWidget,
      );
      await menu(tester, 'dropbox', 'Sync details');
      final dialog = find.byType(AlertDialog);
      expect(
        find.descendant(
          of: dialog,
          matching: find.textContaining('Could not reach'),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: dialog,
          matching: find.textContaining(
            busy
                ? 'Clearing synced data'
                : failure == SyncProviderFailureKind.rateLimited
                ? 'Please wait a few minutes'
                : 'Clearing did not finish',
          ),
        ),
        findsOneWidget,
      );
      expect(find.text('Sync will retry shortly.'), findsNothing);
      expect(
        find.textContaining('Sync will retry automatically'),
        findsNothing,
      );
      if (!busy) {
        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();
        expect(find.text('Send code'), findsNothing);
        expect(find.widgetWithText(FilledButton, 'Retry'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
      } else {
        await tester.tap(find.text('Close'));
      }
      await tester.pumpAndSettle();
    });
  }

  for (final scale in [1.0, 1.8]) {
    testWidgets('clear-code dialog fits with keyboard at text scale $scale', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(320, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      connections.values['dropbox'] = _connection('dropbox');
      await mount(
        tester,
        textScale: scale,
        viewInsets: const EdgeInsets.only(bottom: 280),
      );
      await tester.pumpAndSettle();
      await menu(tester, 'dropbox', 'Clear synced data');
      await tester.tap(find.text('Send code'));
      await tester.pumpAndSettle();
      expect(find.text('Verify to clear'), findsOneWidget);
      expect(find.textContaining('provider-only data'), findsNothing);
      final field = find.byType(TextField);
      await tester.pumpAndSettle();
      expect(tester.getRect(field).bottom, lessThanOrEqualTo(420));
      expect(tester.getRect(field).top, greaterThanOrEqualTo(0));
      final cancel = find.widgetWithText(TextButton, 'Cancel');
      final clear = find.widgetWithText(FilledButton, 'Clear');
      expect(tester.getCenter(cancel).dy, tester.getCenter(clear).dy);
      expect(tester.getRect(clear).bottom, lessThanOrEqualTo(420));
      expect(tester.takeException(), isNull);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      expect(connections.calls, ['clear-code:dropbox']);
    });
  }

  testWidgets('reopening cleanup preserves the original resend deadline', (
    tester,
  ) async {
    connections.values['dropbox'] = _connection('dropbox');
    await mount(tester);
    await tester.pumpAndSettle();
    await menu(tester, 'dropbox', 'Clear synced data');
    await tester.tap(find.text('Send code'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 30));
    await menu(tester, 'dropbox', 'Clear synced data');
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
    expect(find.textContaining('Resend code in'), findsOneWidget);
    expect(connections.calls, ['clear-code:dropbox']);
    await tester.pump(const Duration(seconds: 31));
    await tester.tap(find.text('Send code'));
    await tester.pumpAndSettle();
    expect(connections.calls, ['clear-code:dropbox', 'clear-code:dropbox']);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });

  for (final disconnected in [false, true]) {
    testWidgets(
      'unavailable resume offers no OTP (disconnected=$disconnected)',
      (tester) async {
        connections.values['dropbox'] = _connection(
          'dropbox',
          state: 'clearing',
        );
        connections.unavailableResume = true;
        await mount(tester);
        await tester.pumpAndSettle();
        await menu(tester, 'dropbox', 'Clear synced data');
        if (disconnected) {
          connections.values['dropbox'] = _connection(
            'dropbox',
            state: 'disconnected',
          );
        }
        await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
        await tester.pumpAndSettle();
        expect(find.text('Use a new code'), findsNothing);
        expect(find.text('Send code'), findsNothing);
        expect(
          tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
          isNull,
        );
        expect(
          find.text(
            disconnected ? 'Reconnect this account to continue syncing.' : 'Sign in and approve or recover this device to connect storage.',
          ),
          findsOneWidget,
        );
        expect(connections.calls, ['resume:dropbox']);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
      },
    );
  }

  for (final disconnected in [false, true]) {
    testWidgets(
      'new begin shows recovery after access is lost (disconnected=$disconnected)',
      (tester) async {
        connections.values['dropbox'] = _connection('dropbox');
        connections.unavailableClear = true;
        connections.verificationGate = Completer<void>();
        await mount(tester);
        await tester.pumpAndSettle();
        await menu(tester, 'dropbox', 'Clear synced data');
        await tester.tap(find.text('Send code'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '123456');
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
        await tester.pump();
        if (disconnected) {
          connections.values['dropbox'] = _connection(
            'dropbox',
            state: 'disconnected',
          );
          connections.notifyListeners();
        }
        connections.verificationGate!.complete();
        await tester.pumpAndSettle();
        expect(find.textContaining('Could not verify the code'), findsNothing);
        expect(
          find.text(
            disconnected ? 'Reconnect this account to continue syncing.' : 'Sign in and approve or recover this device to connect storage.',
          ),
          findsOneWidget,
        );
        expect(find.byType(TextField), findsNothing);
        expect(
          tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
          isNull,
        );
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
      },
    );
  }

  for (final failure in [
    SyncProviderFailureKind.unavailable,
    SyncProviderFailureKind.rateLimited,
  ]) {
    testWidgets('OTP failure displays its cooldown ($failure)', (tester) async {
      connections.values['dropbox'] = _connection('dropbox');
      connections.otpFailure = failure;
      await mount(tester);
      await tester.pumpAndSettle();
      await menu(tester, 'dropbox', 'Clear synced data');
      await tester.tap(find.text('Send code'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Resend code in'), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );
      expect(connections.calls, ['clear-code:dropbox']);
      connections.otpFailure = null;
      await tester.pump(const Duration(seconds: 61));
      await tester.tap(find.text('Send code'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);
      expect(connections.calls, ['clear-code:dropbox', 'clear-code:dropbox']);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    });
  }

  testWidgets('code resend waits for cooldown and never clears automatically', (
    tester,
  ) async {
    connections.values['dropbox'] = _connection('dropbox');
    await mount(tester);
    await tester.pumpAndSettle();
    await menu(tester, 'dropbox', 'Clear synced data');
    await tester.tap(find.text('Send code'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(
            find.widgetWithText(TextButton, 'Resend code in 60s'),
          )
          .onPressed,
      isNull,
    );
    await tester.enterText(find.byType(TextField), '123456');
    await tester.pump();
    expect(connections.calls, ['clear-code:dropbox']);
    await tester.pump(const Duration(seconds: 60));
    await tester.tap(find.text('Resend code'));
    await tester.pumpAndSettle();
    expect(connections.calls, ['clear-code:dropbox', 'clear-code:dropbox']);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'details distinguish incomplete sync from pending local changes',
    (tester) async {
      final l10n = lookupAppLocalizations(const Locale('en'));
      connections.values['dropbox'] = _connection('dropbox');
      (service.session!.scheduler as _Scheduler).progress['dropbox:1'] =
          const SyncConnectionProgress(pendingLocalChanges: true);
      await mount(tester);
      await tester.pumpAndSettle();
      await menu(tester, 'dropbox', l10n.externalSyncDetails);
      expect(find.text('Sync has not fully completed yet'), findsOneWidget);
      expect(find.text(l10n.externalSyncState('pending')), findsOneWidget);
      expect(find.text('No successful sync yet'), findsNothing);
      await tester.tap(find.widgetWithText(TextButton, l10n.retry));
      await tester.pump();
      expect(service.refreshCalls, 1);
      final session = service.session! as _Session;
      session.updateProgress(
        'dropbox:1',
        const SyncConnectionProgress(running: true, pendingLocalChanges: true),
      );
      await tester.pump();
      expect(find.text(l10n.externalSyncState('pending')), findsNothing);
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, l10n.retry))
            .onPressed,
        isNull,
      );
      session.updateProgress(
        'dropbox:1',
        const SyncConnectionProgress(pendingLocalChanges: true),
      );
      await tester.pump();
      expect(find.text(l10n.externalSyncState('pending')), findsOneWidget);
      session.updateProgress(
        'dropbox:1',
        SyncConnectionProgress(lastSuccess: DateTime.utc(2026, 11, 23, 12)),
      );
      await tester.pump();
      expect(find.text(l10n.externalSyncState('pending')), findsNothing);
      expect(find.text('Sync has not fully completed yet'), findsNothing);
      expect(find.textContaining('Last completed sync:'), findsOneWidget);
    },
  );

  for (final outcome in [
    SyncRefreshOutcome.unavailable,
    SyncRefreshOutcome.deferred,
  ]) {
    testWidgets(
      'details reports $outcome and preserves it across late updates',
      (tester) async {
        connections.values['dropbox'] = _connection('dropbox');
        service.outcome = outcome;
        await mount(tester);
        await tester.pumpAndSettle();
        final l10n = lookupAppLocalizations(const Locale('en'));
        await menu(tester, 'dropbox', l10n.externalSyncDetails);
        await tester.tap(find.widgetWithText(TextButton, l10n.retry));
        await tester.pumpAndSettle();
        final message = outcome == SyncRefreshOutcome.unavailable
            ? l10n.noConnectionAvailable
            : l10n.syncPaused;
        expect(find.text(message), findsOneWidget);
        service.notifyListeners();
        await tester.pump();
        expect(find.text(message), findsOneWidget);
        (service.session! as _Session).updateProgress(
          'dropbox:1',
          const SyncConnectionProgress(running: true),
        );
        await tester.pump();
        expect(find.text(message), findsNothing);
      },
    );
  }

  testWidgets(
    'details prevents duplicate retries and ignores completion after close',
    (tester) async {
      connections.values['dropbox'] = _connection('dropbox');
      final gate = service.gate = Completer<void>();
      await mount(tester);
      await tester.pumpAndSettle();
      final l10n = lookupAppLocalizations(const Locale('en'));
      await menu(tester, 'dropbox', l10n.externalSyncDetails);
      await tester.tap(find.widgetWithText(TextButton, l10n.retry));
      await tester.pump();
      expect(service.refreshCalls, 1);
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, l10n.loading))
            .onPressed,
        isNull,
      );
      service.session = null;
      service.notifyListeners();
      await tester.pumpAndSettle();
      gate.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  for (final withError in [false, true]) {
    testWidgets(
      'newer provider failure supersedes Retry success (error map: $withError)',
      (tester) async {
        connections.values['dropbox'] = _connection('dropbox');
        await mount(tester);
        await tester.pumpAndSettle();
        final l10n = lookupAppLocalizations(const Locale('en'));
        await menu(tester, 'dropbox', l10n.externalSyncDetails);
        await tester.tap(find.widgetWithText(TextButton, l10n.retry));
        await tester.pumpAndSettle();
        expect(find.text('Sync complete'), findsOneWidget);
        connections.values['dropbox'] = _connection(
          'dropbox',
          state: 'reconnect_required',
        );
        if (withError) {
          connections.failures['dropbox'] =
              SyncProviderFailureKind.reconnectRequired;
        }
        service.notifyListeners();
        await tester.pumpAndSettle();
        expect(
          find.text(l10n.externalSyncFailure('reconnectRequired')),
          findsOneWidget,
        );
        expect(find.text('Sync complete'), findsNothing);
      },
    );
  }

  testWidgets('details close when the active library session changes', (
    tester,
  ) async {
    connections.values['dropbox'] = _connection('dropbox');
    await mount(tester);
    await tester.pumpAndSettle();
    await menu(
      tester,
      'dropbox',
      lookupAppLocalizations(const Locale('en')).externalSyncDetails,
    );
    expect(find.byType(AlertDialog), findsOneWidget);
    service.session = null;
    service.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final language in ['en', 'pt', 'id', 'ja', 'ko', 'tr', 'zh']) {
    testWidgets('compact cards and details fit narrow large text: $language', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final locale = Locale(language);
      final l10n = lookupAppLocalizations(locale);
      connections.values['google_drive'] = _connection('google_drive');
      (service.session!.scheduler as _Scheduler).progress['google_drive:1'] =
          const SyncConnectionProgress(
            blockedEntities: 1,
            notesRequiringUnlock: 1,
          );
      await mount(tester, locale: locale, textScale: 1.8);
      await tester.pumpAndSettle();
      expect(find.byType(Switch), findsNothing);
      expect(
        find.descendant(
          of: find.byType(Card),
          matching: find.byType(TextButton),
        ),
        findsNothing,
      );
      await menu(tester, 'google_drive', l10n.externalSyncDetails);
      expect(find.text(l10n.externalSyncUnlockSketches), findsOneWidget);
      expect(tester.takeException(), isNull);
      final scheduler = service.session!.scheduler as _Scheduler;
      scheduler.progress['google_drive:1'] = const SyncConnectionProgress(
        blockedEntities: 1,
        failure: SyncProviderFailureKind.sourceRead,
      );
      service.session!.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text(l10n.externalSyncFailure('sourceRead')), findsOneWidget);
      expect(find.text(l10n.externalSyncBlocked), findsNothing);
      expect(tester.takeException(), isNull);
      Navigator.of(tester.element(find.byType(AlertDialog))).pop();
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(card('nextcloud'), 250);
      await tester.ensureVisible(card('nextcloud'));
      await tester.pumpAndSettle();
      await tester.tap(card('nextcloud'));
      await tester.pumpAndSettle();
      expect(find.text(l10n.externalSyncServer), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'radio selection switches provider and preserves connected accounts',
    (tester) async {
      connections.values['google_drive'] = _connection('google_drive');
      connections.values['dropbox'] = _connection('dropbox');
      await mount(tester);
      await tester.pumpAndSettle();
      expect(selection.selectedProvider, 'firebase');
      await tester.tap(card('google_drive'));
      await tester.pumpAndSettle();
      expect(selection.selectedProvider, 'google_drive');
      expect(selection.allowsCurrentAccount, false);
      expect(selection.allowsProvider('dropbox'), false);
      await tester.tap(card('dropbox'));
      await tester.pumpAndSettle();
      expect(selection.selectedProvider, 'dropbox');
      expect(selection.allowsProvider('google_drive'), false);
      expect(connections.values.length, 2);
      await tester.tap(card('firebase'));
      await tester.pumpAndSettle();
      expect(selection.allowsCurrentAccount, true);
      expect(selection.allowsProvider('dropbox'), false);
    },
  );

  testWidgets(
    'card opens dialog before launching consent and cancellation stays available',
    (tester) async {
      await mount(tester);
      await tester.pumpAndSettle();
      await tester.tap(card('google_drive'));
      await tester.pumpAndSettle();
      expect(connections.calls, kIsWeb ? ['prepare:google_drive'] : isEmpty);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Google Drive'),
        ),
        findsOneWidget,
      );
      if (!kIsWeb) {
        await connections.prepareOAuth('google_drive');
        await tester.pumpAndSettle();
        final label = tester.renderObject<RenderBox>(
          find.text('Continue in browser'),
        );
        expect(
          label.size.width,
          closeTo(label.getMaxIntrinsicWidth(double.infinity), 0.1),
        );
      }
      connections.busy = true;
      connections.notifyListeners();
      await tester.pump();
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const ValueKey('storage-connection-info')),
            )
            .onPressed,
        isNull,
      );
      connections.busy = false;
      connections.notifyListeners();
      await tester.pump();
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(connections.calls.last, 'cancel:google_drive');
      expect(find.byType(AlertDialog), findsNothing);
    },
  );

  testWidgets('Dropbox opens authorization on the first Connect click', (
    tester,
  ) async {
    await mount(tester);
    await tester.pumpAndSettle();
    await tester.ensureVisible(card('dropbox'));
    await tester.tap(card('dropbox'));
    await tester.pumpAndSettle();
    expect(connections.calls, kIsWeb ? ['prepare:dropbox'] : isEmpty);
    expect(find.text('Continue in browser'), findsNothing);
    await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
    await tester.pumpAndSettle();
    expect(connections.calls, ['prepare:dropbox', 'authorize:dropbox']);
    expect(selection.selectedProvider, 'dropbox');
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets(
    'failed initial consent leaves an unconnected card, without a built-in menu',
    (tester) async {
      connections.failures['dropbox'] = SyncProviderFailureKind.unavailable;
      await mount(tester);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: card('firebase'),
          matching: find.byType(PopupMenuButton<String>),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: card('dropbox'),
          matching: find.text('Not connected · Free'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: card('dropbox'),
          matching: find.textContaining('Needs attention'),
        ),
        findsNothing,
      );
      expect(connections.values.containsKey('dropbox'), false);
      // Existing connections must still surface operational errors.
      connections.values['dropbox'] = _connection('dropbox');
      connections.notifyListeners();
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: card('dropbox'),
          matching: find.textContaining('Needs attention'),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets('browser prepares a fresh Dropbox flow after a popup failure', (
    tester,
  ) async {
    connections.failAuthorization = true;
    await mount(tester);
    await tester.pumpAndSettle();
    await tester.ensureVisible(card('dropbox'));
    await tester.tap(card('dropbox'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
    await tester.pumpAndSettle();
    expect(connections.calls, [
      'prepare:dropbox',
      'authorize:dropbox',
      'prepare:dropbox',
    ]);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text(
          lookupAppLocalizations(const Locale('en'))
              .externalSyncFailure('reconnectRequired'),
        ),
      ),
      findsOneWidget,
    );
    connections.failAuthorization = false;
    await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
    await tester.pumpAndSettle();
    expect(connections.calls.last, 'authorize:dropbox');
    expect(selection.selectedProvider, 'dropbox');
    expect(find.byType(AlertDialog), findsNothing);
  }, skip: !kIsWeb);

  testWidgets('Drive keeps shared setup guidance after a rejected grant', (
    tester,
  ) async {
    connections.failAuthorization = true;
    connections.authorizationFailure =
        SyncProviderFailureKind.sharedSetupRequired;
    await mount(tester);
    await tester.pumpAndSettle();
    await tester.ensureVisible(card('google_drive'));
    await tester.tap(card('google_drive'));
    await tester.pumpAndSettle();
    final l10n = lookupAppLocalizations(const Locale('en'));
    Finder inDialog(String text) => find.descendant(
      of: find.byType(AlertDialog),
      matching: find.text(text),
    );
    expect(inDialog(l10n.externalSyncNativeSetupPrompt), findsNothing);
    await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
    await tester.pumpAndSettle();
    expect(connections.calls, [
      'prepare:google_drive',
      'authorize:google_drive',
    ]);
    expect(inDialog(l10n.externalSyncNativeSetupPrompt), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await tester.tap(card('google_drive'));
    await tester.pumpAndSettle();
    expect(inDialog(l10n.externalSyncNativeSetupPrompt), findsOneWidget);
  }, skip: kIsWeb);

  testWidgets('Drive keeps the title and Connect on one line at large text', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await mount(tester, textScale: 2);
    await tester.pumpAndSettle();
    await tester.tap(card('google_drive'));
    await tester.pumpAndSettle();
    final title = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.text('Google Drive'),
    );
    final label = tester.renderObject<RenderParagraph>(title);
    expect(label.maxLines, 1);
    expect(label.overflow, TextOverflow.ellipsis);
    expect(label.didExceedMaxLines, isTrue);
    final info = find.byKey(const ValueKey('storage-connection-info'));
    expect(
      tester.getTopRight(title).dx,
      lessThanOrEqualTo(tester.getTopLeft(info).dx + 0.1),
    );
    final connect = find.widgetWithText(FilledButton, 'Connect');
    final buttonLabel = tester.renderObject<RenderParagraph>(
      find.descendant(of: connect, matching: find.text('Connect')),
    );
    expect(
      buttonLabel.size.width,
      closeTo(buttonLabel.getMaxIntrinsicWidth(double.infinity), 0.1),
    );
    expect(buttonLabel.didExceedMaxLines, isFalse);
    await tester.tap(connect);
    await tester.pumpAndSettle();
    expect(connections.calls, [
      'prepare:google_drive',
      'authorize:google_drive',
    ]);
  });

  testWidgets('closing Drive consent leaves a saved connection unselected', (
    tester,
  ) async {
    connections.values['google_drive'] = _connection('google_drive');
    connections.failures['google_drive'] =
        SyncProviderFailureKind.reconnectRequired;
    connections.cancelAuthorization = true;
    await mount(tester);
    await tester.pumpAndSettle();
    await tester.tap(card('google_drive'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
    await tester.pumpAndSettle();
    expect(connections.calls.last, 'authorize:google_drive');
    expect(selection.selectedProvider, 'firebase');
    expect(selectionWrites, isEmpty);
    expect(find.widgetWithText(FilledButton, 'Connect'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    if (!kIsWeb) {
      expect(connections.browserRetries, isEmpty);
      await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
      await tester.pumpAndSettle();
      expect(connections.browserRetries, ['google_drive']);
    }
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(card('google_drive'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(FilledButton, 'Connect'), findsOneWidget);
    expect(selectionWrites, isEmpty);
  });

  testWidgets('legacy grants offer direct authorization', (tester) async {
    connections.values['google_drive'] = _connection('google_drive');
    (service.session!.scheduler as _Scheduler).progress['google_drive:1'] =
        const SyncConnectionProgress(
          failure: SyncProviderFailureKind.sharedSetupRequired,
        );
    await mount(tester);
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: card('google_drive'),
        matching: find.text('Sign in to Google Drive on this device.'),
      ),
      findsOneWidget,
    );
    await tester.tap(card('google_drive'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Google Drive'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Sign in to Google Drive on this device.'),
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('storage-connection-info')));
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Sign in to the connected Google Drive account on this device. Your notes stay encrypted.',
      ),
      findsOneWidget,
    );
    expect(selection.selectedProvider, 'firebase');
    expect(connections.calls, kIsWeb ? ['prepare:google_drive'] : isEmpty);
  });

  testWidgets(
    'successful consent closes the dialog and selects only the new provider',
    (tester) async {
      await mount(tester);
      await tester.pumpAndSettle();
      await tester.tap(card('google_drive'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
      await tester.pumpAndSettle();
      expect(connections.calls, [
        'prepare:google_drive',
        'authorize:google_drive',
      ]);
      expect(find.byType(AlertDialog), findsNothing);
      expect(selection.selectedProvider, 'google_drive');
      expect(selection.allowsCurrentAccount, false);
      expect(selection.allowsProvider('dropbox'), false);
      await tester.tap(
        find.descendant(
          of: card('firebase'),
          matching: find.byType(Radio<String>),
        ),
      );
      await tester.pumpAndSettle();
      expect(selection.selectedProvider, 'firebase');
      expect(selection.allowsProvider('google_drive'), false);
    },
  );

  for (final provider in ['google_drive', 'nextcloud']) {
    testWidgets('$provider never returns to Connect while success dismisses', (
      tester,
    ) async {
      selectionGate = Completer<void>();
      await mount(tester);
      await tester.pumpAndSettle();
      await tester.ensureVisible(card(provider));
      await tester.tap(card(provider));
      await tester.pumpAndSettle();
      if (provider == 'nextcloud') {
        await tester.tap(find.text('Use an app password'));
        await tester.pumpAndSettle();
        final fields = find.byType(TextFormField);
        await tester.enterText(fields.at(0), 'https://cloud.example.com');
        await tester.enterText(fields.at(1), 'alex');
        await tester.enterText(fields.at(2), 'test-app-password');
      }
      await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
      await tester.pump();
      // Inspect the outgoing route before its animation finishes. A settled
      // frame alone misses the idle-button flash reported after consent.
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Connect'), findsNothing);
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.widgetWithText(FilledButton, 'Connect'), findsNothing);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(AlertDialog), findsNothing);
      expect(selection.selectedProvider, 'firebase');
      selectionGate!.complete();
      await tester.pumpAndSettle();
      expect(selection.selectedProvider, provider);
    });
  }

  testWidgets('cancellation reports when authorization already completed', (
    tester,
  ) async {
    connections.cancelled = false;
    await mount(tester);
    await tester.pumpAndSettle();
    await tester.tap(card('google_drive'));
    await tester.pumpAndSettle();
    if (!kIsWeb) {
      await connections.prepareOAuth('google_drive');
      await tester.pumpAndSettle();
    }
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Authorization finished before cancellation.'),
      findsOneWidget,
    );
    expect(selection.selectedProvider, 'firebase');
  });

  testWidgets('disconnect identifies the provider at large text', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    connections.values['google_drive'] = _connection('google_drive');
    await mount(tester, textScale: 2);
    await tester.pumpAndSettle();
    await menu(tester, 'google_drive', 'Disconnect');
    final provider = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.text('Google Drive'),
    );
    expect(
      tester.renderObject<RenderParagraph>(provider).didExceedMaxLines,
      isFalse,
    );
    expect(
      tester.getBottomLeft(provider).dy,
      lessThan(tester.getTopLeft(find.widgetWithText(TextButton, 'Cancel')).dy),
    );
    expect(connections.calls, isEmpty);
    await tester.tap(find.widgetWithText(TextButton, 'Disconnect'));
    await tester.pumpAndSettle();
    expect(connections.calls, ['disconnect:google_drive']);
    expect(
      find.textContaining('Access revocation could not be confirmed'),
      findsOneWidget,
    );
  });

  testWidgets(
    'key mismatch hides reconnect and offers recovery through the menu',
    (tester) async {
      connections.values['dropbox'] = _connection('dropbox');
      connections.recovery.add('dropbox');
      await mount(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('storage-menu-dropbox')));
      await tester.pumpAndSettle();
      expect(find.text('Reconnect'), findsNothing);
      expect(find.text('Account and encryption'), findsOneWidget);
    },
  );

  testWidgets(
    'Nextcloud browser login uses a separate gesture and retains the grant for setup retry',
    (tester) async {
      var launches = 0, polls = 0;
      connections.failNextcloud = true;
      connections.loginFactory = (server) => NextcloudLoginFlow(
        server: server,
        isCurrent: () => true,
        launch: (_) async {
          launches++;
          return true;
        },
        client: MockClient((request) async {
          if (request.url.path.endsWith('/index.php/login/v2')) {
            return http.Response(
              jsonEncode({
                'poll': {
                  'token': 'private-poll',
                  'endpoint': '$server/login/v2/poll',
                },
                'login': '$server/login/v2/flow/private-browser',
              }),
              200,
            );
          }
          if (request.url.path.endsWith('/poll')) {
            polls++;
            return http.Response(
              jsonEncode({
                'server': '$server',
                'loginName': 'alice',
                'appPassword': 'browser-password',
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'ocs': {
                'meta': {'statuscode': 200},
                'data': {'id': 'alice'},
              },
            }),
            200,
          );
        }),
      );
      await mount(tester);
      await tester.ensureVisible(card('nextcloud'));
      await tester.pumpAndSettle();
      await tester.tap(card('nextcloud'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextFormField).first,
        'https://cloud.example',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Sign In'));
      await tester.pumpAndSettle();
      expect(launches, 0);
      await tester.tap(find.widgetWithText(FilledButton, 'Continue'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.textContaining('browser-password'), findsNothing);
      connections.failNextcloud = false;
      await tester.tap(find.widgetWithText(FilledButton, 'Continue'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(connections.nextcloud!.password, 'browser-password');
      expect(connections.nextcloud!.davUserId, 'alice');
      expect(launches, 1);
      expect(polls, 1);
    },
  );

  testWidgets(
    'Nextcloud validates HTTPS and keeps the app password out of the settings display',
    (tester) async {
      await mount(tester);
      await tester.ensureVisible(card('nextcloud'));
      await tester.pumpAndSettle();
      await tester.tap(card('nextcloud'));
      await tester.pumpAndSettle();
      expect(find.byType(TextFormField), findsOneWidget);
      await tester.tap(find.text('Use an app password'));
      await tester.pumpAndSettle();
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'http://cloud.example.com');
      await tester.enterText(fields.at(1), 'alex');
      await tester.enterText(fields.at(2), 'private-app-password');
      final secretField = tester.widget<TextField>(
        find.descendant(of: fields.at(2), matching: find.byType(TextField)),
      );
      expect(secretField.obscureText, isTrue);
      await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
      await tester.pumpAndSettle();
      expect(connections.nextcloud, isNull);
      expect(find.textContaining('Enter an HTTPS server URL'), findsOneWidget);
      await tester.enterText(
        fields.at(0),
        'https://cloud.example.com/nextcloud',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
      await tester.pumpAndSettle();
      expect(
        connections.nextcloud!.server.toString(),
        'https://cloud.example.com/nextcloud',
      );
      expect(connections.nextcloud!.username, 'alex');
      expect(connections.nextcloud!.password, 'private-app-password');
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('private-app-password'), findsNothing);
    },
  );

  for (final provider in ['webdav', 'nextcloud']) {
    testWidgets(
      '$provider keeps instructions behind info and fits a narrow keyboard viewport',
      (tester) async {
        tester.view.physicalSize = const Size(360, 780);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await mount(
          tester,
          textScale: 1.3,
          viewInsets: const EdgeInsets.only(bottom: 280),
        );
        await tester.scrollUntilVisible(card(provider), 200);
        await tester.ensureVisible(card(provider));
        await tester.pumpAndSettle();
        await tester.tap(card(provider));
        await tester.pumpAndSettle();
        expect(find.textContaining('cross-origin'), findsNothing);
        expect(
          find.byType(TextFormField),
          provider == 'webdav' ? findsNWidgets(3) : findsOneWidget,
        );
        final cancel = find.widgetWithText(TextButton, 'Cancel');
        final primary = find.byType(FilledButton).last;
        expect(
          tester.getCenter(cancel).dy,
          closeTo(tester.getCenter(primary).dy, 1),
        );
        expect(tester.getRect(primary).bottom, lessThanOrEqualTo(500));
        expect(tester.takeException(), isNull);
        await tester.tap(find.byKey(const ValueKey('storage-connection-info')));
        await tester.pumpAndSettle();
        expect(find.textContaining('cross-origin'), findsOneWidget);
        await tester.tap(find.widgetWithText(TextButton, 'Close'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(
          find.byType(TextFormField),
          provider == 'webdav' ? findsNWidgets(3) : findsOneWidget,
        );
      },
    );
  }

  testWidgets('WebDAV uses the manual form and selects only after connecting', (
    tester,
  ) async {
    await mount(tester);
    await tester.scrollUntilVisible(card('webdav'), 180);
    await tester.ensureVisible(card('webdav'));
    await tester.pumpAndSettle();
    await tester.tap(card('webdav'));
    await tester.pumpAndSettle();
    expect(find.text('Open browser'), findsNothing);
    final fields = find.byType(TextFormField);
    expect(fields, findsNWidgets(3));
    await tester.enterText(fields.at(0), 'http://dav.example.test/folder');
    await tester.enterText(fields.at(1), 'alice');
    await tester.enterText(fields.at(2), 'private-app-password');
    await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
    await tester.pumpAndSettle();
    expect(connections.webdav, isNull);
    await tester.enterText(fields.at(0), 'https://dav.example.test/folder');
    await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
    await tester.pumpAndSettle();
    expect(connections.webdav!.server.path, '/folder');
    expect(connections.webdav!.password, 'private-app-password');
    expect(find.byType(AlertDialog), findsNothing);
    expect(selection.selectedProvider, 'webdav');
  });

  testWidgets(
    'unavailable account offers recovery and does not show connection controls',
    (tester) async {
      service.session = null;
      await mount(tester);
      expect(
        find.text(
          'Sign in and approve or recover this device to connect storage.',
        ),
        findsOneWidget,
      );
      expect(find.text('Connect'), findsNothing);
      expect(find.text('Account and encryption'), findsOneWidget);
    },
  );
}

StorageConnection _connection(
  String provider, {
  bool enabled = true,
  String state = 'ready',
  String clearOperationId = '',
}) => StorageConnection(
  provider: provider,
  libraryId: 'library',
  clearOperationId: clearOperationId,
  accountLabel: '$provider account',
  encryptedCapability: 'encrypted',
  generation: 1,
  enabled: enabled,
  state: state,
);

class _Service extends ChangeNotifier implements ExternalSyncService {
  _Service(this.session);
  int refreshCalls = 0;
  SyncRefreshOutcome outcome = SyncRefreshOutcome.complete;
  Completer<void>? gate;
  @override
  Future<SyncRefreshOutcome?> refreshWithOutcome() async {
    refreshCalls++;
    await gate?.future;
    return outcome;
  }

  @override
  LibrarySyncSession? session;
  @override
  bool initializing = false;
  @override
  SyncProviderFailureKind? get failure => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Session extends ChangeNotifier implements LibrarySyncSession {
  _Session(this.connections);
  void updateProgress(String id, SyncConnectionProgress value) {
    (scheduler as _Scheduler).progress[id] = value;
    notifyListeners();
  }

  @override
  final StorageConnectionController connections;
  @override
  final SyncScheduler scheduler = _Scheduler();
  @override
  final SyncStatusStore status = _History();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Connections extends ChangeNotifier
    implements StorageConnectionController {
  @override
  bool hasMetadata = true;
  final values = <String, StorageConnection>{};
  final states = <String, StorageConnectionAction>{};
  final recovery = <String>{};
  final calls = <String>[];
  StorageDavAccess? nextcloud, webdav;
  bool cancelled = true;
  bool busy = false;
  bool cancelAuthorization = false;
  bool failAuthorization = false;
  SyncProviderFailureKind authorizationFailure =
      SyncProviderFailureKind.reconnectRequired;
  final failures = <String, SyncProviderFailureKind>{};
  final authorizationFailures = <String, SyncProviderFailureKind>{};
  final browserRetries = <String>[];
  bool failNextcloud = false;
  Completer<void>? clearGate;
  bool failClear = false;
  bool rejectClearCode = false;
  bool unavailableClear = false;
  SyncProviderFailureKind? otpFailure;
  bool rejectResume = false;
  bool uncertainResume = false;
  bool unavailableResume = false;
  @override
  DateTime Function() now = DateTime.now;
  final retryAt = <String, DateTime>{};
  @override
  int clearOtpRetrySeconds(String provider) {
    final remaining = retryAt[provider]?.difference(now()).inMilliseconds ?? 0;
    return remaining <= 0 ? 0 : (remaining / 1000).ceil();
  }

  bool rateLimitVerification = false;
  Completer<void>? verificationGate;
  bool uncertainClearCode = false;
  NextcloudLoginFlow Function(Uri)? loginFactory;
  @override
  NextcloudLoginFlow createNextcloudLogin(Uri server) => loginFactory!(server);
  @override
  Map<String, StorageConnection> get connections => values;
  @override
  Map<String, StorageConnectionAction> get actions => states;
  @override
  Map<String, SyncProviderFailureKind> get errors => failures;
  @override
  SyncProviderFailureKind? authorizationError(String provider) =>
      authorizationFailures[provider];
  @override
  SyncProviderFailureKind? get metadataFailure => null;
  @override
  bool isBusy(String provider) => busy;
  @override
  bool isSelected(String provider) => values[provider]?.enabled == true;
  @override
  bool canCancelOAuth(String provider) => states.containsKey(provider);
  @override
  Future<bool> cancelOAuth(String provider) async {
    calls.add('cancel:$provider');
    states.remove(provider);
    notifyListeners();
    return cancelled;
  }

  @override
  bool isLocallyStopped(String provider) => false;
  @override
  bool needsKeyRecovery(String provider) => recovery.contains(provider);
  @override
  Future<void> setEnabled(String provider, bool enabled) async {
    calls.add('$provider:$enabled');
    values[provider] = _connection(provider, enabled: enabled);
    notifyListeners();
  }

  StorageUsage? usage;
  @override
  Future<StorageUsage?> readStorageUsage(String provider) async => usage;

  @override
  Future<Map<String, dynamic>> requestClearOtp(String provider) async {
    calls.add('clear-code:$provider');
    retryAt[provider] = now().add(const Duration(seconds: 60));
    if (otpFailure != null) throw SyncProviderFailure(otpFailure!);
    return {'requestId': 'request'};
  }

  @override
  Future<void> clearSyncedData(
    String provider,
    String requestId,
    String code,
    Future<void> Function() drain, {
    void Function(StorageClearStage stage)? onProgress,
  }) async {
    expect(requestId, 'request');
    expect(code, '123456');
    calls.add('clear:$provider');
    onProgress?.call(StorageClearStage.verifying);
    await verificationGate?.future;
    if (rateLimitVerification) {
      throw const SyncProviderFailure(SyncProviderFailureKind.rateLimited);
    }
    if (unavailableClear) {
      throw const SyncProviderFailure(
        SyncProviderFailureKind.reconnectRequired,
      );
    }
    if (rejectClearCode) throw const StorageClearCodeRejected();
    if (uncertainClearCode) throw const StorageClearNotConfirmed();
    retryAt.remove(provider);
    values[provider] = _connection(provider, enabled: false, state: 'clearing');
    onProgress?.call(StorageClearStage.deleting);
    await clearGate?.future;
    if (failClear) throw StateError('Cleanup failed');
  }

  @override
  Future<void> resumeSyncedDataClear(
    String provider,
    Future<void> Function() drain, {
    void Function(StorageClearStage stage)? onProgress,
  }) async {
    calls.add('resume:$provider');
    if (unavailableResume) {
      throw const SyncProviderFailure(
        SyncProviderFailureKind.reconnectRequired,
      );
    }
    if (rejectResume) throw const StorageClearVerificationRequired();
    if (uncertainResume) throw const StorageClearNotConfirmed();
    onProgress?.call(StorageClearStage.deleting);
    await clearGate?.future;
    if (failClear) throw StateError('Cleanup failed');
    values[provider] = _connection(provider, enabled: false);
  }

  @override
  Future<bool> disconnect(String provider) async {
    calls.add('disconnect:$provider');
    values.remove(provider);
    notifyListeners();
    return false;
  }

  @override
  Future<void> prepareOAuth(
    String provider, {
    bool useDefaultBrowser = false,
  }) async {
    calls.add('prepare:$provider');
    if (useDefaultBrowser) browserRetries.add(provider);
    authorizationFailures.remove(provider);
    states[provider] = StorageConnectionAction.awaitingConsent;
    notifyListeners();
  }

  @override
  Future<bool> authorizeOAuth(String provider) async {
    calls.add('authorize:$provider');
    if (cancelAuthorization) {
      states.remove(provider);
      notifyListeners();
      return false;
    }
    if (failAuthorization) {
      authorizationFailures[provider] = authorizationFailure;
      notifyListeners();
      throw SyncProviderFailure(authorizationFailure);
    }
    states.remove(provider);
    values[provider] = _connection(provider);
    notifyListeners();
    return true;
  }

  @override
  Future<void> connectWebDav(StorageDavAccess access) async {
    webdav = access;
    values['webdav'] = _connection('webdav');
    notifyListeners();
  }

  @override
  Future<void> connectNextcloud(StorageDavAccess access) async {
    if (failNextcloud) {
      throw const SyncProviderFailure(SyncProviderFailureKind.unavailable);
    }
    nextcloud = access;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Scheduler extends ChangeNotifier implements SyncScheduler {
  @override
  final Map<String, SyncConnectionProgress> progress = {};
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _History implements SyncStatusStore {
  @override
  Map<String, DateTime> get lastSuccess => {
    'google_drive:1': DateTime.utc(2026, 10, 20, 12),
  };
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
