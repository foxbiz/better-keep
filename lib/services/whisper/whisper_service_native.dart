import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:whisper_flutter_new/whisper_flutter_new.dart';

export 'whisper_types.dart';

import 'whisper_model_file.dart';
import 'whisper_types.dart';

/// Native-only extension for WhisperModel mapping
extension WhisperModelSizeNativeExtension on WhisperModelSize {
  WhisperModel get whisperModel {
    switch (this) {
      case WhisperModelSize.tiny:
        return WhisperModel.tiny;
      case WhisperModelSize.base:
        return WhisperModel.base;
      case WhisperModelSize.small:
        return WhisperModel.small;
      case WhisperModelSize.medium:
        return WhisperModel.medium;
      case WhisperModelSize.largeV1:
        return WhisperModel.largeV1;
      case WhisperModelSize.largeV2:
        return WhisperModel.largeV2;
    }
  }
}

/// Service for managing Whisper model and transcription
/// Also exported as WhisperModelService for backwards compatibility
class WhisperService {
  WhisperService._();

  static final WhisperService instance = WhisperService._();

  /// Default model to use
  static const WhisperModelSize defaultModelSize = WhisperModelSize.tiny;

  /// Current model size
  WhisperModelSize _currentModelSize = defaultModelSize;
  WhisperModelSize get currentModelSize => _currentModelSize;

  final _models = <WhisperModelSize, WhisperModelFile>{};
  Future<void> _pending = Future.value();

  // The plugin checks existence and may start its own unverified download if
  // the model disappears between validation and its native request.
  Future<T> _serialized<T>(Future<T> Function() action) {
    final result = _pending.then((_) => action());
    _pending = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Whether the service is available on this platform
  bool get isAvailable =>
      Platform.isAndroid || Platform.isIOS || Platform.isMacOS;

  /// Whether a download is in progress
  bool _isDownloading = false;
  bool get isDownloading => _isDownloading;

  Future<WhisperModelFile> _model(WhisperModelSize size) async {
    final cached = _models[size];
    if (cached != null) return cached;
    final directory = Platform.isAndroid
        ? await getApplicationSupportDirectory()
        : await getLibraryDirectory();
    final file = File(size.whisperModel.getPath(directory.path));
    final model = WhisperModelFile.forModel(file, size);
    await model.discardPartial();
    return _models[size] = model;
  }

  Future<bool> isModelDownloaded([WhisperModelSize? modelSize]) async {
    if (!isAvailable) return false;
    final model = await _model(modelSize ?? _currentModelSize);
    return model.isValid();
  }

  Future<int> getDownloadedModelSize([WhisperModelSize? modelSize]) async {
    if (!isAvailable) return 0;
    final model = await _model(modelSize ?? _currentModelSize);
    return await model.isValid() ? model.length : 0;
  }

  // getVersion() does not open the model. Check the actual bytes instead.
  Future<bool> initialize([WhisperModelSize? modelSize]) async {
    final size = modelSize ?? _currentModelSize;
    if (!await isModelDownloaded(size)) return false;
    _currentModelSize = size;
    return true;
  }

  /// [isCancelled] is checked before the native request starts. A request that
  /// waited in the queue may no longer own its recording.
  ///
  /// Returns null for silence or a cancelled request. Throws when the model or
  /// the native request fails, so a failure is never mistaken for silence.
  Future<String?> transcribe(
    String audioPath, {
    String? language,
    bool Function()? isCancelled,
  }) {
    final size = _currentModelSize;
    return _serialized(() async {
      try {
        if (isCancelled?.call() ?? false) return null;
        if (!await isModelDownloaded(size)) {
          throw StateError('Whisper model unavailable');
        }
        final model = await _model(size);
        if (isCancelled?.call() ?? false) return null;
        final whisper = Whisper(
          model: size.whisperModel,
          modelDir: model.file.parent.path,
        );
        final result = await whisper.transcribe(
          transcribeRequest: TranscribeRequest(
            audio: audioPath,
            isTranslate: false,
            isNoTimestamps: true,
            splitOnWord: true,
          ),
        );
        final text = result.text.trim();
        return text.isEmpty ? null : text;
      } catch (e) {
        debugPrint('Whisper transcription failed: ${e.runtimeType}');
        rethrow;
      }
    });
  }

  Future<void> deleteModel([WhisperModelSize? modelSize]) {
    final size = modelSize ?? _currentModelSize;
    return _serialized(() async {
      final model = await _model(size);
      if (await model.file.exists()) await model.file.delete();
      _models.remove(size);
    });
  }

  Future<String?> downloadModel({
    WhisperModelSize? modelSize,
    void Function(int received, int total)? onProgress,
  }) async {
    if (!isAvailable || _isDownloading) return null;
    final size = modelSize ?? _currentModelSize;
    _isDownloading = true;
    try {
      return await _serialized(() async {
        final model = await _model(size);
        if (!await model.isValid()) {
          const host =
              'https://huggingface.co/ggerganov/whisper.cpp/resolve/main';
          final url = Uri.parse('$host/${size.fileName}');
          final client = http.Client();
          try {
            final response = await client
                .send(http.Request('GET', url))
                .timeout(WhisperModelFile.stallTimeout);
            if (response.statusCode != 200) {
              throw HttpException('HTTP ${response.statusCode}');
            }
            await model.save(response.stream, onProgress);
          } finally {
            client.close();
          }
        }
        _currentModelSize = size;
        return model.file.path;
      });
    } catch (e) {
      debugPrint('Failed to download Whisper model: ${e.runtimeType}');
      return null;
    } finally {
      _isDownloading = false;
    }
  }

  void dispose() => _models.clear();
}

/// Type alias for backwards compatibility with settings page
typedef WhisperModelService = WhisperService;
