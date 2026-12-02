import 'package:better_keep/services/firebase_sync_preference.dart';
import 'package:better_keep/services/monetization/plan_service.dart';
import 'package:better_keep/services/monetization/entitlements.dart';

import 'dart:async';
import 'dart:io';

import 'package:better_keep/l10n/app_localizations.dart';
import 'package:better_keep/components/sync_progress_widget.dart';
import 'package:better_keep/models/app_progress.dart';
import 'package:better_keep/services/auth_service.dart';
import 'package:better_keep/services/sync_presentation.dart';
import 'package:better_keep/services/cloud_session_recovery.dart';
import 'package:better_keep/services/note_sync_service.dart';
import 'package:better_keep/services/note_sync_batch.dart';
import 'package:better_keep/services/note_sort_service.dart';
import 'package:better_keep/services/label_sync_service.dart';
import 'package:better_keep/services/e2ee/e2ee_service.dart';
import 'package:better_keep/services/post_sign_in_coordinator.dart';
import 'package:better_keep/state.dart';
import 'package:better_keep/utils/manual_sync_refresh.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(() {
    NoteSortService.refreshOperationOverride = () async =>
        SyncRefreshOutcome.complete;
    NoteSortService().syncStatus.value = SyncProgress.idle;
    AuthService.cloudRecovery.stop();
    AuthService.cloudRecovery.setForeground(false);
    AppState.set('show_sync_progress', true);
    NoteSyncService().isSyncing.value = false;
    LabelSyncService().isSyncing.value = false;
    NoteSyncService().syncStatus.value = SyncProgress.idle;
    LabelSyncService().syncStatus.value = SyncProgress.idle;
  });
  tearDown(() {
    NoteSortService.refreshOperationOverride = null;
    NoteSyncService.refreshOperationOverride = null;
    LabelSyncService.refreshOperationOverride = null;
    AuthService.cloudRecovery.stop();
  });

  Future<void> mountFeedback(WidgetTester tester, {Locale? locale}) =>
      tester.pumpWidget(
        MaterialApp(
          locale: locale,
          scaffoldMessengerKey: AppState.scaffoldMessengerKey,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: Stack(
                fit: StackFit.expand,
                children: [
                  SyncRefreshButton(
                    onRefresh: () => refreshSyncFromUser(context),
                  ),
                  const SyncProgressWidget(),
                ],
              ),
            ),
          ),
        ),
      );

  testWidgets('upload animation stays still when reduced motion is enabled', (
    tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await mountFeedback(tester);
    SyncPresentation.instance.value = const SyncProgress(
      SyncPhase.syncing,
      notes: (
        stage: NoteTransferStage.uploading,
        done: 1,
        total: 4,
        minutesLeft: null,
        change: null,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final icon = find.byKey(const ValueKey('upload_activity'));
    List<Offset> shaft() {
      final canvas = TestRecordingCanvas();
      tester
          .widget<CustomPaint>(icon)
          .painter!
          .paint(canvas, tester.getSize(icon));
      return canvas.invocations
          .map((c) => c.invocation)
          .singleWhere((c) => c.memberName == #drawLine)
          .positionalArguments
          .take(2)
          .cast<Offset>()
          .toList();
    }

    expect(icon, findsOneWidget);
    final before = shaft();
    await tester.pump(const Duration(milliseconds: 700));
    expect(shaft(), before);
  });

  testWidgets(
    'compact transfer keeps its width and accessible progress across themes',
    (tester) async {
      tester.view.physicalSize = const Size(320, 844);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final semantics = tester.ensureSemantics();
      for (final theme in [
        ThemeData.light(),
        ThemeData.dark(),
        ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Colors.purple)),
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(
              body: Stack(children: [SyncProgressWidget(bottom: 84)]),
            ),
          ),
        );
        double? width;
        for (final done in [1, 25, 99, 100]) {
          SyncPresentation.instance.value = SyncProgress(
            SyncPhase.syncing,
            notes: (
              stage: NoteTransferStage.uploading,
              done: done,
              total: 100,
              minutesLeft: 3,
              change: NoteChange.trashed,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          final pill = tester.getRect(
            find.byKey(const ValueKey('sync_progress')),
          );
          width ??= pill.width;
          expect(pill.width, width);
          expect(pill.bottom, lessThanOrEqualTo(760));
          expect(pill.top, greaterThanOrEqualTo(0));
          expect(find.text('Moving notes to trash'), findsOneWidget);
          expect(find.text('About 3 min left'), findsNothing);
          expect(
            tester
                .getSemantics(find.byType(LinearProgressIndicator))
                .getSemanticsData()
                .value,
            '$done%',
          );
          expect(
            find.bySemanticsLabel('Moving notes to trash'),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        }
      }
      await tester.pumpWidget(const SizedBox());
      semantics.dispose();
    },
  );

  group('with the real Material font', () {
    setUpAll(() async {
      Directory? fonts;
      for (
        Directory? dir = Directory(
          Platform.environment['FLUTTER_ROOT'] ?? Platform.resolvedExecutable,
        );
        dir != null && fonts == null;
        dir = dir.parent.path == dir.path ? null : dir.parent
      ) {
        final candidate = Directory(
          '${dir.path}/bin/cache/artifacts/material_fonts',
        );
        if (candidate.existsSync()) fonts = candidate;
      }
      if (fonts == null) {
        fail(
          'Roboto not found: run with flutter test or set FLUTTER_ROOT to a '
          'Flutter SDK with bin/cache/artifacts/material_fonts.',
        );
      }
      final loader = FontLoader('Roboto');
      for (final name in [
        'Roboto-Regular.ttf',
        'Roboto-Medium.ttf',
        'Roboto-Bold.ttf',
      ]) {
        loader.addFont(
          File('${fonts.path}/$name')
              .readAsBytes()
              .then((bytes) => ByteData.sublistView(bytes)),
        );
      }
      await loader.load();
    });

    for (final bold in [false, true]) {
      testWidgets('Turkish labels never break inside a word (bold: $bold)', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(320, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        for (final scale in [1.0, 2.0, 3.1]) {
          for (final change in [...NoteChange.values, null]) {
            await tester.pumpWidget(
              MaterialApp(
                theme: ThemeData(fontFamily: 'Roboto'),
                locale: const Locale('tr'),
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                home: MediaQuery(
                  data: MediaQueryData(
                    size: const Size(320, 844),
                    textScaler: TextScaler.linear(scale),
                    boldText: bold,
                  ),
                  child: const Scaffold(
                    body: Stack(children: [SyncProgressWidget(bottom: 84)]),
                  ),
                ),
              ),
            );
            SyncPresentation.instance.value = SyncProgress(
              SyncPhase.syncing,
              notes: (
                stage: NoteTransferStage.uploading,
                done: 99,
                total: 100,
                minutesLeft: null,
                change: change,
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
            expect(tester.takeException(), isNull);
            final paragraph = tester
                .renderObjectList<RenderParagraph>(
                  find.descendant(
                    of: find.byKey(const ValueKey('compact_transfer')),
                    matching: find.byType(RichText),
                  ),
                )
                .first;
            final text = paragraph.text.toPlainText();
            double top(int index) => paragraph
                .getBoxesForSelection(
                  TextSelection(baseOffset: index, extentOffset: index + 1),
                )
                .first
                .top;
            double width(String word) {
              final painter = TextPainter(
                text: TextSpan(text: word, style: paragraph.text.style),
                textDirection: TextDirection.ltr,
                textScaler: paragraph.textScaler,
              )..layout();
              final result = painter.width;
              painter.dispose();
              return result;
            }

            final column = tester
                .getSize(find.byKey(const ValueKey('compact_transfer')))
                .width;
            var start = 0;
            for (final word in text.split(' ')) {
              final fits = width(word) <= column;
              for (
                var index = start + 1;
                index < start + word.length;
                index++
              ) {
                if (!fits) break;
                expect(
                  top(index),
                  top(index - 1),
                  reason: '"$word" breaks although it fits, at $scale',
                );
              }
              start += word.length + 1;
            }
          }
        }
        await tester.pumpWidget(const SizedBox());
      });
    }
  });

  for (final scale in [1.0, 3.1]) {
    testWidgets('Turkish percentage stays accessible and whole at $scale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 844);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('tr'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(
            body: Stack(children: [SyncProgressWidget(bottom: 84)]),
          ),
        ),
      );
      SyncPresentation.instance.value = const SyncProgress(
        SyncPhase.syncing,
        notes: (
          stage: NoteTransferStage.uploading,
          done: 99,
          total: 100,
          minutesLeft: null,
          change: NoteChange.trashed,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(
        tester
            .getSemantics(find.byType(LinearProgressIndicator))
            .getSemanticsData()
            .value,
        '99%',
      );
      final label = tester.getRect(find.text('Notlar çöp kutusuna taşınıyor'));
      final percent = tester.getRect(find.text('%99'));
      if (scale == 1) {
        expect(percent.left, greaterThan(label.right));
      } else {
        expect(percent.top, greaterThanOrEqualTo(label.bottom));
      }
      await tester.pumpWidget(const SizedBox());
      semantics.dispose();
    });
  }

  for (final (reason, outcome) in [
    ('localStorage', SyncRefreshOutcome.localStorageFailure),
    ('sourceRead', SyncRefreshOutcome.sourceReadFailure),
  ]) {
    for (final showPill in [true, false]) {
      testWidgets(
        '$reason guidance reaches ${showPill ? 'pill' : 'snackbar'} with recovery action',
        (tester) async {
          AppState.set('show_sync_progress', showPill);
          await mountFeedback(tester);
          final context = tester.element(find.byType(SyncRefreshButton));
          final request = SyncPresentation.instance.beginManual(() => true);
          SyncPresentation.instance.finishManual(request, outcome);
          showSyncRefreshFeedback(context, outcome);
          await tester.pumpAndSettle();
          final l10n = AppLocalizations.of(context)!;
          expect(find.text(l10n.externalSyncFailure(reason)), findsOneWidget);
          expect(find.text(l10n.syncFailed), findsNothing);
          expect(
            find.byType(SnackBar),
            showPill ? findsNothing : findsOneWidget,
          );
          expect(
            reason == 'sourceRead'
                ? find.text(l10n.syncViewNotes)
                : showPill
                ? find.byTooltip(l10n.retry)
                : find.text(l10n.retry),
            findsOneWidget,
          );
        },
      );
    }
  }

  testWidgets('retry wait is quiet, offers immediate retry, then fades away', (
    tester,
  ) async {
    await mountFeedback(tester);
    SyncPresentation.instance.value = const SyncProgress(
      SyncPhase.retryScheduled,
    );
    await tester.pumpAndSettle();
    expect(find.text('Sync will retry shortly.'), findsOneWidget);
    expect(find.text('Retry now'), findsOneWidget);
    expect(tester.hasRunningAnimations, isFalse);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('Retry now'), findsNothing);
  });

  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets('guided sync actions fit narrow large text: $locale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 844);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await mountFeedback(tester, locale: locale);
      final context = tester.element(find.byType(SyncProgressWidget));
      final l10n = AppLocalizations.of(context)!;
      for (final phase in [
        SyncPhase.sourceReadFailure,
        SyncPhase.notesNeedUnlock,
        SyncPhase.retryScheduled,
      ]) {
        SyncPresentation.instance.value = SyncProgress(phase);
        await tester.pumpAndSettle();
        final action = find.text(
          phase == SyncPhase.retryScheduled
              ? l10n.syncRetryNow
              : l10n.syncViewNotes,
        );
        expect(action, findsOneWidget);
        final pill = tester.getRect(
          find.byKey(const ValueKey('sync_progress')),
        );
        expect(pill.contains(tester.getCenter(action)), isTrue);
        expect(tester.takeException(), isNull);
      }
    });
  }

  for (final width in [320.0, 390.0, 800.0]) {
    testWidgets('long status stays above FAB at width $width and large text', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final fabBottom = width == 800 ? 24.0 : 8.0;
      const safeBottom = 34.0;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: MediaQuery(
            data: MediaQueryData(
              size: Size(width, 844),
              padding: const EdgeInsets.only(bottom: safeBottom),
              textScaler: const TextScaler.linear(2),
            ),
            child: Scaffold(
              body: Stack(
                fit: StackFit.expand,
                children: [
                  SyncProgressWidget(bottom: fabBottom + 64 + 12),
                  Positioned(
                    right: 24,
                    bottom: fabBottom + safeBottom,
                    child: SizedBox.square(
                      dimension: 64,
                      child: FloatingActionButton(
                        onPressed: () {},
                        child: const Icon(Icons.add),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      final request = SyncPresentation.instance.beginManual(() => true);
      SyncPresentation.instance.finishManual(
        request,
        SyncRefreshOutcome.uploadRestricted,
      );
      await tester.pumpAndSettle();
      final pill = tester.getRect(find.byKey(const ValueKey('sync_progress')));
      final fab = tester.getRect(find.byType(FloatingActionButton));
      expect(pill.overlaps(fab), isFalse);
      expect(fab.top - pill.bottom, greaterThanOrEqualTo(12));
      expect(pill.left, greaterThanOrEqualTo(16));
      expect(pill.right, lessThanOrEqualTo(width - 16));
      expect(
        find.text(
          'Saved on this device. Upgrade to Pro to upload to Better Keep cloud.',
        ),
        findsOneWidget,
      );
      expect(find.byTooltip('Retry'), findsNothing);
      final retryRequest = SyncPresentation.instance.beginManual(() => true);
      SyncPresentation.instance.finishManual(
        retryRequest,
        SyncRefreshOutcome.failed,
      );
      await tester.pumpAndSettle();
      final failure = tester.getRect(
        find.byKey(const ValueKey('sync_progress')),
      );
      expect(failure.bottom, lessThanOrEqualTo(fab.top - 12));
      final labelHeight = tester.getSize(find.text('Sync failed')).height;
      expect(
        failure.height,
        lessThanOrEqualTo(labelHeight.clamp(48, double.infinity) + 16),
      );
      expect(
        tester.getSize(find.widgetWithIcon(IconButton, Icons.refresh)),
        const Size(48, 48),
      );
      for (final (phase, message) in [
        (SyncPhase.storageFull, 'Storage full'),
        (SyncPhase.localStorageFailure, 'Sync could not access data'),
      ]) {
        SyncPresentation.instance.value = SyncProgress(phase);
        await tester.pumpAndSettle();
        final card = tester.getRect(
          find
              .descendant(
                of: find.byType(Card),
                matching: find.byType(Material),
              )
              .first,
        );
        final label = tester.getRect(find.textContaining(message));
        if (width == 320) expect(label.height, greaterThan(48));
        expect(label.top - card.top, greaterThanOrEqualTo(4));
        expect(card.bottom - label.bottom, greaterThanOrEqualTo(4));
        expect(card.bottom, lessThanOrEqualTo(fab.top - 12));
        expect(tester.takeException(), isNull);
      }
      AuthService.cloudRecovery.start('synthetic-account');
      AuthService.cloudRecovery.state.value = CloudSessionState.ready;
      NoteSyncService().isSyncing.value = true;
      for (final stage in [
        NoteTransferStage.downloading,
        NoteTransferStage.uploading,
      ]) {
        NoteSyncService().syncStatus.value = SyncProgress(
          SyncPhase.syncing,
          notes: (
            stage: stage,
            done: 1234,
            total: 5678,
            minutesLeft: 3,
            change: stage == NoteTransferStage.uploading
                ? NoteChange.trashed
                : null,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        final uploading = stage == NoteTransferStage.uploading;
        expect(find.text('5.68K notes'), findsNothing);
        if (uploading) {
          expect(find.byKey(const ValueKey('upload_activity')), findsOneWidget);
          List<Offset> shaft() {
            final painter = tester
                .widget<CustomPaint>(
                  find.byKey(const ValueKey('upload_activity')),
                )
                .painter!;
            final canvas = TestRecordingCanvas();
            painter.paint(canvas, const Size.square(20));
            return canvas.invocations
                .map((call) => call.invocation)
                .singleWhere((call) => call.memberName == #drawLine)
                .positionalArguments
                .take(2)
                .cast<Offset>()
                .toList();
          }

          final before = shaft();
          expect(
            before.last.dy,
            lessThan(before.first.dy),
            reason: 'Upload arrow points upward',
          );
          await tester.pump(const Duration(milliseconds: 400));
          expect(shaft(), isNot(before), reason: 'Upload animation moves');
        }
        final label = tester.getRect(
          find.text(uploading ? 'Moving notes to trash' : 'Downloading notes'),
        );
        final percent = tester.getRect(find.text('21%'));
        final progressBar = tester.getRect(
          find.byType(LinearProgressIndicator),
        );
        expect(find.text('About 3 min left'), findsNothing);
        expect(find.textContaining('1.23K'), findsNothing);
        expect(
          percent.left > label.right || percent.top >= label.bottom,
          isTrue,
          reason: 'Percentage sits beside the label or below whole words',
        );
        expect(progressBar.top, greaterThanOrEqualTo(label.bottom));
        expect(progressBar.top, greaterThanOrEqualTo(percent.bottom));
        expect(progressBar.height, 3);
        expect(find.text('21%'), findsOneWidget);
        final bar = tester.widget<LinearProgressIndicator>(
          find.byType(LinearProgressIndicator),
        );
        expect(bar.value, closeTo(1234 / 5678, 0.0001));
        final transferPill = tester.getRect(
          find.byKey(const ValueKey('sync_progress')),
        );
        expect(transferPill.bottom, lessThanOrEqualTo(fab.top - 12));
        expect(transferPill.left, greaterThanOrEqualTo(16));
        expect(transferPill.right, lessThanOrEqualTo(width - 16));
        expect(tester.takeException(), isNull);
        NoteSyncService().syncStatus.value = SyncProgress(
          SyncPhase.syncing,
          notes: (
            stage: stage,
            done: 1233,
            total: 1234,
            minutesLeft: 1,
            change: null,
          ),
        );
        await tester.pump();
        expect(find.text('99%'), findsOneWidget);
        final exactPill = tester.getRect(
          find.byKey(const ValueKey('sync_progress')),
        );
        expect(exactPill.bottom, lessThanOrEqualTo(fab.top - 12));
        expect(exactPill.left, greaterThanOrEqualTo(16));
        expect(exactPill.right, lessThanOrEqualTo(width - 16));
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('a swipe during checking cannot hide a subsequent failure', (
    tester,
  ) async {
    await mountFeedback(tester);
    final request = SyncPresentation.instance.beginManual(() => true);
    await tester.pump(const Duration(milliseconds: 300));
    final pill = find.byKey(const ValueKey('sync_progress'));
    await tester.drag(pill, const Offset(0, 100));
    await tester.pumpAndSettle();
    expect(pill, findsNothing);
    SyncPresentation.instance.finishManual(request, SyncRefreshOutcome.failed);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Retry'), findsOneWidget);
    await tester.drag(pill, const Offset(0, 100));
    await tester.pumpAndSettle();
    expect(pill, findsNothing);
    SyncPresentation.instance.value = const SyncProgress(
      SyncPhase.failed,
      failedCount: 3,
    );
    await tester.pumpAndSettle();
    expect(pill, findsNothing);

    final next = SyncPresentation.instance.beginManual(() => true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.drag(pill, const Offset(0, 100));
    await tester.pump(const Duration(milliseconds: 16));
    expect(pill, findsOneWidget);
    SyncPresentation.instance.finishManual(next, SyncRefreshOutcome.failed);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Retry'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a covered Home route reports a manual failure on the current screen',
    (tester) async {
      await mountFeedback(tester);
      final home = tester.element(find.byType(SyncProgressWidget));
      final request = SyncPresentation.instance.beginManual(() => true);
      Navigator.of(home)
          .push(MaterialPageRoute<void>(builder: (_) => const Scaffold()));
      await tester.pumpAndSettle();
      SyncPresentation.instance.finishManual(
        request,
        SyncRefreshOutcome.failed,
      );
      showSyncRefreshFeedback(home, SyncRefreshOutcome.failed);
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('Retry waits for an active bulk restore', (tester) async {
    await mountFeedback(tester);
    final request = SyncPresentation.instance.beginManual(() => true);
    SyncPresentation.instance.finishManual(request, SyncRefreshOutcome.failed);
    await tester.pumpAndSettle();
    final done = Completer<void>();
    final batch = NoteSyncBatch();
    addTearDown(batch.reset);
    final restore = batch.run(
      NoteSyncBatch.threshold,
      (_) => done.future,
      isEmptyLibrary: () async => true,
    );
    await tester.pumpAndSettle();
    final retry = find.byWidgetPredicate(
      (w) => w is IconButton && w.tooltip == 'Retry',
    );
    expect(tester.widget<IconButton>(retry).onPressed, isNull);
    await refreshSyncFromUser(tester.element(find.byType(SyncProgressWidget)));
    expect(SyncPresentation.instance.isManualRefresh, isFalse);
    done.complete();
    await restore;
    await tester.pump();
    expect(tester.widget<IconButton>(retry).onPressed, isNotNull);
    await tester.pumpWidget(const SizedBox());
  });

  for (final cardEnabled in [true, false]) {
    testWidgets(
      'an online settings timeout offers one working retry, pill $cardEnabled',
      (tester) async {
        final preference = FirebaseSyncPreference(
          currentUid: () => 'test-account',
          watch: (_) => const Stream.empty(),
          write: (_, _) => throw UnimplementedError(),
        )..bind('test-account');
        FirebaseSyncPreference.instanceOverride = preference;
        addTearDown(() {
          FirebaseSyncPreference.instanceOverride = null;
          preference.dispose();
        });
        AppState.set('show_sync_progress', cardEnabled);
        await mountFeedback(tester);
        final context = tester.element(find.byType(SyncProgressWidget));
        final refresh = refreshSyncFromUser(context);
        await tester.pump(const Duration(seconds: 11));
        await refresh;
        await tester.pumpAndSettle();
        expect(find.text('Sync failed'), findsOneWidget);
        expect(
          find.byType(SnackBar),
          cardEnabled ? findsNothing : findsOneWidget,
        );
        final retry = cardEnabled
            ? find.byTooltip('Retry')
            : find.text('Retry');
        expect(retry, findsOneWidget);
        await tester.tap(retry);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(SyncPresentation.instance.isManualRefresh, isTrue);
        expect(find.text('Sync failed'), findsNothing);
        await tester.pump(const Duration(seconds: 11));
        await tester.pumpAndSettle();
        expect(find.text('Sync failed'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );
    testWidgets(
      'all-source pause shows provider guidance once, pill $cardEnabled',
      (tester) async {
        final previous = FirebaseSyncPreference.instanceOverride;
        final snapshots = StreamController<FirebaseSyncSelection>.broadcast(
          sync: true,
        );
        final preference = FirebaseSyncPreference(
          currentUid: () => 'qa',
          watch: (_) => snapshots.stream,
          write: (_, enabled) async =>
              FirebaseSyncSelection(enabled, confirmed: true),
        );
        FirebaseSyncPreference.instanceOverride = preference;
        preference.bind('qa');
        snapshots.add(
          const FirebaseSyncSelection(
            false,
            provider: 'none',
            confirmed: true,
            firebaseDownloads: false,
          ),
        );
        addTearDown(() async {
          FirebaseSyncPreference.instanceOverride = previous;
          preference.dispose();
          await snapshots.close();
        });
        AppState.set('show_sync_progress', cardEnabled);
        await mountFeedback(tester);
        final context = tester.element(find.byType(SyncRefreshButton));
        final request = SyncPresentation.instance.beginManual(() => true);
        SyncPresentation.instance.finishManual(
          request,
          SyncRefreshOutcome.deferred,
        );
        showSyncRefreshFeedback(context, SyncRefreshOutcome.deferred);
        await tester.pumpAndSettle();
        expect(
          find.text('Choose one provider to sync your notes across devices.'),
          findsOneWidget,
        );
        expect(find.text('Sync paused. Please retry.'), findsNothing);
        expect(
          find.byType(SnackBar),
          cardEnabled ? findsNothing : findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'offline refresh stays silent with progress card $cardEnabled',
      (tester) async {
        final response = Completer<void>();
        var calls = 0;
        NoteSyncService.refreshOperationOverride = () {
          calls++;
          return response.future;
        };
        LabelSyncService.refreshOperationOverride = () async {};
        AppState.set('show_sync_progress', cardEnabled);
        await mountFeedback(tester);

        await tester.tap(find.byType(IconButton));
        await tester.tap(find.byType(IconButton));
        expect(calls, 1);
        response.completeError(TimeoutException('offline'));
        await tester.pumpAndSettle();

        expect(find.text('No connection available.'), findsNothing);
        expect(find.byKey(const ValueKey('sync_progress')), findsNothing);
        expect(find.byType(SnackBar), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'post-login preparation remains visible with progress card $cardEnabled',
      (tester) async {
        final oldEncryption = E2EEService.instance.status.value;
        addTearDown(() {
          AuthService.postSignInState.value = PostSignInState.idle;
          E2EEService.instance.status.value = oldEncryption;
        });
        AppState.set('show_sync_progress', cardEnabled);
        E2EEService.instance.status.value = E2EEStatus.ready;
        AuthService.postSignInState.value = PostSignInState.running(
          PostSignInStage.auxiliaryServices,
        );
        AuthService.cloudRecovery.start('synthetic-account');
        await mountFeedback(tester);
        await tester.pump(const Duration(seconds: 10));
        expect(
          find.text('Preparing sync…'),
          cardEnabled ? findsOneWidget : findsNothing,
        );
        expect(
          find.byType(CircularProgressIndicator),
          cardEnabled ? findsNothing : findsOneWidget,
        );
        expect(find.text('Sync complete'), findsNothing);
        AuthService.cloudRecovery.state.value = CloudSessionState.ready;
        NoteSyncService().isSyncing.value = true;
        await tester.pump();
        expect(
          find.text('Syncing...'),
          cardEnabled ? findsOneWidget : findsNothing,
        );
        AuthService.postSignInState.value = PostSignInState.ready;
        NoteSyncService().syncStatus.value = const SyncProgress(
          SyncPhase.complete,
        );
        NoteSyncService().isSyncing.value = false;
        await tester.pump();
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(
          find.text('Sync complete'),
          cardEnabled ? findsOneWidget : findsNothing,
        );
        await tester.pumpWidget(const SizedBox());
      },
    );

    for (final access in [
      Entitlements.free,
      Entitlements.lite,
      Entitlements.pro,
    ]) {
      testWidgets(
        'restricted result for $access with progress card $cardEnabled',
        (tester) async {
          final entitlements =
              PlanService.instance.entitlementsNotifier
                  as ValueNotifier<Entitlements>;
          final previous = entitlements.value;
          entitlements.value = access;
          addTearDown(() => entitlements.value = previous);
          tester.view.reset();
          tester.view.physicalSize = const Size(320, 640);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          AppState.set('show_sync_progress', cardEnabled);
          await mountFeedback(tester);
          final context = tester.element(find.byType(SyncRefreshButton));
          final request = SyncPresentation.instance.beginManual(() => true);
          SyncPresentation.instance.finishManual(
            request,
            SyncRefreshOutcome.uploadRestricted,
          );
          showSyncRefreshFeedback(context, SyncRefreshOutcome.uploadRestricted);
          await tester.pumpAndSettle();
          expect(
            find.text(
              access.realtimeCloudSync
                  ? 'Saved on this device. Enable Better Keep cloud to sync changes.'
                  : 'Saved on this device. Upgrade to Pro to upload to Better Keep cloud.',
            ),
            findsOneWidget,
          );
          expect(find.text('Sync complete'), findsNothing);
          expect(
            find.byType(SnackBar),
            cardEnabled ? findsNothing : findsOneWidget,
          );
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox());
        },
      );
    }
    testWidgets(
      'first frame acknowledges refresh with progress card $cardEnabled',
      (tester) async {
        final notes = Completer<void>();
        final labels = Completer<void>();
        NoteSyncService.refreshOperationOverride = () => notes.future;
        LabelSyncService.refreshOperationOverride = () => labels.future;
        AppState.set('show_sync_progress', cardEnabled);
        await mountFeedback(tester);
        await tester.tap(find.byType(IconButton));
        await tester.pump();
        expect(
          find.byType(CircularProgressIndicator),
          cardEnabled ? findsNothing : findsOneWidget,
        );
        expect(
          find.text('Checking connection…'),
          cardEnabled ? findsOneWidget : findsNothing,
        );
        notes.complete();
        await tester.pump();
        expect(
          find.byType(CircularProgressIndicator),
          cardEnabled ? findsNothing : findsOneWidget,
        );
        expect(find.text('Sync complete'), findsNothing);
        labels.complete();
        await tester.pump();
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('Sync complete'), findsOneWidget);
        expect(
          find.byType(SnackBar),
          cardEnabled ? findsNothing : findsOneWidget,
        );
        await tester.pumpAndSettle(const Duration(seconds: 4));
      },
    );
  }

  testWidgets('label-only activity is visible without old note counts', (
    tester,
  ) async {
    AuthService.cloudRecovery.start('synthetic-account');
    AuthService.cloudRecovery.state.value = CloudSessionState.ready;
    NoteSyncService().syncStatus.value = const SyncProgress(
      SyncPhase.syncing,
      notes: (
        stage: NoteTransferStage.downloading,
        done: 4,
        total: 5,
        minutesLeft: 1,
        change: null,
      ),
    );
    await mountFeedback(tester);
    LabelSyncService().isSyncing.value = true;
    await tester.pump();
    expect(find.text('Syncing...'), findsOneWidget);
    expect(find.textContaining('4/5'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    LabelSyncService().isSyncing.value = false;
    LabelSyncService().syncStatus.value = const SyncProgress(
      SyncPhase.complete,
    );
    await tester.pump();
    expect(find.text('Sync complete'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pumpWidget(const SizedBox());
    NoteSyncService().syncStatus.value = SyncProgress.idle;
  });

  testWidgets(
    'account switch starts a new request and suppresses old feedback',
    (tester) async {
      final old = Completer<void>();
      final next = Completer<void>();
      var calls = 0;
      var labelCalls = 0;
      NoteSyncService.refreshOperationOverride = () =>
          ++calls == 1 ? old.future : next.future;
      LabelSyncService.refreshOperationOverride = () async {
        labelCalls++;
      };
      await mountFeedback(tester);
      final context = tester.element(find.byType(SyncRefreshButton));
      final first = refreshSyncFromUser(context);
      expect(identical(first, refreshSyncFromUser(context)), isTrue);
      await tester.pump(); // Let the old account's transfer actually start.
      AuthService.cloudRecovery.stop();
      final second = refreshSyncFromUser(context);
      expect(identical(first, second), isFalse);
      old.complete();
      await tester.pump();
      expect(find.text('No connection available.'), findsNothing);
      expect(SyncPresentation.instance.value.isActive, isTrue);
      next.complete();
      await tester.pump();
      await Future.wait([first, second]);
      expect(labelCalls, 1);
      expect(find.text('Sync complete'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('disposed refresh host cannot publish a snackbar', (
    tester,
  ) async {
    final response = Completer<void>();
    NoteSyncService.refreshOperationOverride = () => response.future;
    LabelSyncService.refreshOperationOverride = () async {};
    await mountFeedback(tester);
    await tester.tap(find.byType(IconButton));
    await tester.pumpWidget(const SizedBox());
    response.completeError(TimeoutException('offline'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(SyncPresentation.instance.value.isActive, isFalse);
  });

  test(
    'external refresh starts independently of an unavailable Firebase attempt',
    () async {
      final firebase = Completer<SyncRefreshOutcome>();
      var started = false, labelsCalled = false;
      final refresh = runManualSyncRefresh(
        notes: () => firebase.future,
        labels: () async {
          labelsCalled = true;
          return SyncRefreshOutcome.complete;
        },
        external: () async {
          started = true;
          return SyncRefreshOutcome.complete;
        },
      );
      await pumpEventQueue();
      expect(started, true);
      firebase.complete(SyncRefreshOutcome.unavailable);
      expect(await refresh, SyncRefreshOutcome.unavailable);
      expect(labelsCalled, false);
    },
  );

  test('external-only refresh never attempts Firebase and preserves provider failures', () async {
    for (final outcome in SyncRefreshOutcome.values) {
      expect(
        await runManualSyncRefresh(
          firebaseEnabled: false,
          notes: () async => throw StateError('Firebase must stay paused'),
          labels: () async => throw StateError('Firebase must stay paused'),
          external: () async => outcome,
        ),
        outcome,
      );
    }
    expect(
      await runManualSyncRefresh(
        firebaseEnabled: false,
        notes: () async => throw StateError('Unexpected'),
        labels: () async => throw StateError('Unexpected'),
        external: () async => null,
      ),
      SyncRefreshOutcome.deferred,
    );
  });

  test('ordering runs after successful data reconciliation and its failure is preserved', () async {
    final calls = <String>[];
    expect(
      await runManualSyncRefresh(
        notes: () async {
          calls.add('notes');
          return SyncRefreshOutcome.complete;
        },
        labels: () async {
          calls.add('labels');
          return SyncRefreshOutcome.complete;
        },
        ordering: () async {
          calls.add('ordering');
          return SyncRefreshOutcome.failed;
        },
      ),
      SyncRefreshOutcome.failed,
    );
    expect(calls, ['notes', 'labels', 'ordering']);
    calls.clear();
    expect(
      await runManualSyncRefresh(
        notes: () async => SyncRefreshOutcome.deferred,
        labels: () async => SyncRefreshOutcome.complete,
        ordering: () async {
          calls.add('ordering');
          return SyncRefreshOutcome.complete;
        },
      ),
      SyncRefreshOutcome.deferred,
    );
    expect(calls, isEmpty);
  });

  test('label failures reach the shared refresh result', () async {
    expect(
      await runManualSyncRefresh(
        notes: () async => SyncRefreshOutcome.deferred,
        labels: () async => SyncRefreshOutcome.failed,
      ),
      SyncRefreshOutcome.failed,
    );
    for (final result in [
      SyncRefreshOutcome.unavailable,
      SyncRefreshOutcome.failed,
    ]) {
      expect(
        await runManualSyncRefresh(
          notes: () async => SyncRefreshOutcome.complete,
          labels: () async => result,
        ),
        result,
      );
    }
    expect(
      await runManualSyncRefresh(
        notes: () async => SyncRefreshOutcome.failed,
        labels: () async => SyncRefreshOutcome.unavailable,
      ),
      SyncRefreshOutcome.failed,
    );
    for (final outcome in SyncRefreshOutcome.values) {
      expect(
        await runManualSyncRefresh(
          notes: () async => SyncRefreshOutcome.uploadRestricted,
          labels: () async => outcome,
        ),
        outcome == SyncRefreshOutcome.complete
            ? SyncRefreshOutcome.uploadRestricted
            : outcome,
      );
    }
  });

  testWidgets(
    'overlapping refresh taps share work and stay silent when offline',
    (tester) async {
      AppState.set('show_sync_progress', false);
      final response = Completer<void>();
      var calls = 0;
      NoteSyncService.refreshOperationOverride = () {
        calls++;
        return response.future;
      };
      LabelSyncService.refreshOperationOverride = () async {};
      await tester.pumpWidget(
        MaterialApp(
          scaffoldMessengerKey: AppState.scaffoldMessengerKey,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => refreshSyncFromUser(context),
                child: const Text('Refresh'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Refresh'));
      await tester.tap(find.text('Refresh'));
      expect(calls, 1);
      response.completeError(TimeoutException('remote transport timeout'));
      await tester.pumpAndSettle();
      expect(find.text('No connection available.'), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
    },
  );

  testWidgets('explicit unavailable refresh keeps the editor clear', (
    tester,
  ) async {
    AppState.set('show_sync_progress', false);
    await tester.pumpWidget(
      MaterialApp(
        scaffoldMessengerKey: AppState.scaffoldMessengerKey,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showSyncRefreshFeedback(
                context,
                SyncRefreshOutcome.unavailable,
              ),
              child: const Text('Refresh'),
            ),
          ),
        ),
      ),
    );
    expect(find.byType(SnackBar), findsNothing);
    await tester.tap(find.text('Refresh'));
    await tester.pumpAndSettle();
    expect(find.text('No connection available.'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });
}
