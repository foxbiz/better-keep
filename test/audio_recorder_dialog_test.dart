import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:better_keep/dialogs/audio_recorder_dialog.dart';
import 'package:better_keep/l10n/app_localization_config.dart';
import 'package:better_keep/services/file_system.dart';
import 'package:better_keep/services/whisper/whisper_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const recorder = MethodChannel('com.llfbandit.record/messages');
  const permissions = MethodChannel('flutter.baseflow.com/permissions/methods');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  const speech = MethodChannel('plugin.csdcorp.com/speech_to_text');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory directory;
  late _Whisper whisper;
  Map<Object?, Object?>? started;
  AudioRecordingResult? result;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('recorder_test');
    SharedPreferences.setMockInitialValues({});
    initializeAccountFileStorage(await SharedPreferences.getInstance());
    whisper = _Whisper();
    started = null;
    result = null;
    messenger.setMockMethodCallHandler(paths, (_) async => directory.path);
    messenger.setMockMethodCallHandler(
      permissions,
      (call) async => {for (final id in call.arguments as List) id: 1},
    );
    messenger.setMockMethodCallHandler(
      speech,
      (call) async => switch (call.method) {
        'initialize' || 'listen' => true,
        _ => null,
      },
    );
    messenger.setMockMethodCallHandler(recorder, (call) async {
      final arguments = call.arguments as Map<Object?, Object?>;
      switch (call.method) {
        case 'create':
          messenger.setMockStreamHandler(
            EventChannel(
              'com.llfbandit.record/events/${arguments['recorderId']}',
            ),
            MockStreamHandler.inline(onListen: (_, _) {}),
          );
        case 'hasPermission':
          return true;
        case 'start':
          started = arguments;
        case 'stop':
          return started!['path'];
        case 'getAmplitude':
          return {'current': -30.0, 'max': -10.0};
      }
      return null;
    });
  });

  tearDown(() async {
    for (final channel in [recorder, permissions, paths, speech]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    await directory.delete(recursive: true);
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
  }

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: betterKeepLocalizationDelegates,
        supportedLocales: betterKeepSupportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                result = await showDialog<AudioRecordingResult>(
                  context: context,
                  builder: (_) => AudioRecorderDialog(whisperService: whisper),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await settle(tester);
  }

  Future<void> press(WidgetTester tester) async {
    await tester.tap(find.byType(FilledButton).first);
    await settle(tester);
  }

  Future<void> save(WidgetTester tester) async {
    await tester.tap(find.byType(TextButton).last);
    await settle(tester);
  }

  bool canSave(WidgetTester tester) =>
      tester.widgetList<TextButton>(find.byType(TextButton)).last.onPressed !=
      null;

  testWidgets(
    'recording started before model verification uses a readable format',
    (tester) async {
      await open(tester);
      await press(tester);
      expect(started, isNotNull);
      expect(whisper.transcribed, isEmpty);

      whisper.model.complete(true);
      await settle(tester);
      await press(tester);

      expect(whisper.transcribed, hasLength(1));
      expect(p.extension(whisper.transcribed.single), '.wav');
      expect(started!['encoder'], 'wav');
      expect(started!['sampleRate'], 16000);
      expect(find.text('spoken words'), findsWidgets);
      expect(canSave(tester), isTrue);
    },
  );

  testWidgets('stopping before model verification waits for the result', (
    tester,
  ) async {
    await open(tester);
    await press(tester);
    await press(tester);
    expect(whisper.transcribed, isEmpty);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(canSave(tester), isFalse);

    whisper.model.complete(true);
    await settle(tester);
    expect(whisper.transcribed, hasLength(1));
    expect(p.extension(whisper.transcribed.single), '.wav');
    expect(find.text('spoken words'), findsWidgets);
    expect(canSave(tester), isTrue);
  });

  for (final failure in [false, true]) {
    testWidgets(
      'a ${failure ? 'failed' : 'negative'} verification keeps the recording',
      (tester) async {
        await open(tester);
        await press(tester);
        await press(tester);
        if (failure) {
          whisper.model.completeError(StateError('unavailable'));
        } else {
          whisper.model.complete(false);
        }
        await settle(tester);

        expect(whisper.transcribed, isEmpty);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        expect(
          find.text('Transcription failed. Please try again.'),
          findsOneWidget,
        );
        expect(canSave(tester), isTrue);
      },
    );
  }

  testWidgets('a failed transcription is not reported as silence', (
    tester,
  ) async {
    const silence = 'No speech detected during recording.';
    const failed = 'Transcription failed. Please try again.';
    whisper
      ..model.complete(true)
      ..transcript = Completer<String?>();
    await open(tester);
    await press(tester);
    await press(tester);
    whisper.transcript!.completeError(StateError('failed to load model'));
    await settle(tester);
    expect(find.text(failed), findsOneWidget);
    expect(find.text(silence), findsNothing);
    expect(canSave(tester), isTrue);

    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    whisper.transcript = Completer<String?>()..complete(null);
    await press(tester);
    await press(tester);
    expect(whisper.transcribed, hasLength(2));
    expect(find.text(failed), findsNothing);
    expect(find.text(silence), findsOneWidget);
    await save(tester);
    expect(result!.path, started!['path']);
    expect(result!.transcription, isNull);
  });

  test(
    'the service reports a missing model and later requests still run',
    () async {
      final service = WhisperService.instance;
      await expectLater(service.transcribe('missing.wav'), throwsStateError);
      expect(
        await service.transcribe('missing.wav', isCancelled: () => true),
        isNull,
      );
    },
  );

  testWidgets('a model check that never resolves releases the recording', (
    tester,
  ) async {
    await open(tester);
    await press(tester);
    await press(tester);
    expect(canSave(tester), isFalse);

    await tester.pump(const Duration(seconds: 20));
    expect(canSave(tester), isFalse);
    await tester.pump(const Duration(seconds: 15));
    await settle(tester);
    expect(canSave(tester), isTrue);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(
      find.text('Transcription failed. Please try again.'),
      findsOneWidget,
    );

    whisper.model.complete(true);
    await settle(tester);
    expect(whisper.transcribed, isEmpty);
    await save(tester);
    expect(result!.path, started!['path']);
    expect(result!.transcription, isNull);
  });

  testWidgets('a transcription that never resolves releases the recording', (
    tester,
  ) async {
    whisper
      ..model.complete(true)
      ..transcript = Completer<String?>();
    await open(tester);
    await press(tester);
    await press(tester);
    expect(p.extension(whisper.transcribed.single), '.wav');
    expect(canSave(tester), isFalse);

    await tester.pump(const Duration(seconds: 110));
    expect(canSave(tester), isFalse);
    expect(whisper.cancelled!(), isFalse);
    await tester.pump(const Duration(minutes: 1));
    await settle(tester);
    expect(whisper.cancelled!(), isTrue);
    expect(canSave(tester), isTrue);
    expect(
      find.text('Transcription failed. Please try again.'),
      findsOneWidget,
    );

    whisper.transcript!.complete('late words');
    await settle(tester);
    expect(find.text('late words'), findsNothing);
    await save(tester);
    expect(result!.path, started!['path']);
    expect(result!.transcription, isNull);
  });

  testWidgets('closing during verification never starts transcription', (
    tester,
  ) async {
    await open(tester);
    await press(tester);
    await press(tester);
    await tester.pumpWidget(const SizedBox());
    whisper.model.complete(true);
    await settle(tester);
    expect(whisper.transcribed, isEmpty);
  });

  testWidgets('a verified model transcribes and a missing one uses M4A', (
    tester,
  ) async {
    whisper.model.complete(true);
    await open(tester);
    await press(tester);
    await press(tester);
    expect(p.extension(whisper.transcribed.single), '.wav');

    await tester.pumpWidget(const SizedBox());
    whisper = _Whisper()..model.complete(false);
    await open(tester);
    await press(tester);
    await press(tester);
    expect(p.extension(started!['path']! as String), '.m4a');
    expect(whisper.transcribed, isEmpty);
    expect(canSave(tester), isTrue);
  });

  // SpeechToText is a process-wide singleton that stays initialized, so these
  // tests come last.
  for (final failure in [true, false]) {
    testWidgets(
      '${failure ? 'a failed' : 'an empty'} Whisper result clears the live preview',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        const preview = 'live words';
        whisper
          ..model.complete(true)
          ..transcript = Completer<String?>();
        await open(tester);
        await press(tester);
        await tester.pump(const Duration(milliseconds: 200));
        await settle(tester);
        await messenger.handlePlatformMessage(
          speech.name,
          speech.codec.encodeMethodCall(
            MethodCall(
              'textRecognition',
              jsonEncode({
                'alternates': [
                  {'recognizedWords': preview, 'confidence': 0.9},
                ],
                'resultType': 0,
              }),
            ),
          ),
          (_) {},
        );
        await tester.pump();
        expect(find.text(preview), findsOneWidget);

        await press(tester);
        expect(whisper.transcribed, hasLength(1));
        expect(find.text('Polishing transcription...'), findsOneWidget);
        expect(canSave(tester), isFalse);

        if (failure) {
          whisper.transcript!.completeError(StateError('native failure'));
        } else {
          whisper.transcript!.complete(null);
        }
        await settle(tester);
        expect(find.text(preview), findsNothing);
        expect(
          find.text('Transcription failed. Please try again.'),
          failure ? findsOneWidget : findsNothing,
        );
        expect(
          find.text('No speech detected during recording.'),
          failure ? findsNothing : findsOneWidget,
        );
        expect(canSave(tester), isTrue);

        await save(tester);
        expect(result!.path, started!['path']);
        expect(result!.transcription, isNull);
        expect(result!.title, isNull);
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
      },
    );
  }
}

class _Whisper extends Fake implements WhisperService {
  // Created on first use: errors do not cross from the setUp zone into a test.
  late final model = Completer<bool>();
  final transcribed = <String>[];
  Completer<String?>? transcript;
  bool Function()? cancelled;

  @override
  bool get isAvailable => true;

  @override
  Future<bool> isModelDownloaded([WhisperModelSize? modelSize]) => model.future;

  @override
  Future<String?> transcribe(
    String audioPath, {
    String? language,
    bool Function()? isCancelled,
  }) async {
    cancelled = isCancelled;
    transcribed.add(audioPath);
    return transcript?.future ?? 'spoken words';
  }
}
