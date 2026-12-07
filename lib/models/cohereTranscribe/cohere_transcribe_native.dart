import 'dart:typed_data';

import 'package:fonnx/extensions/uint8list.dart';

import 'cohere_transcribe.dart';
import 'cohere_transcribe_isolate.dart';

CohereTranscribe getCohereTranscribe(CohereTranscribeBundle bundle) =>
    CohereTranscribeNative(bundle);

class CohereTranscribeNative implements CohereTranscribe {
  CohereTranscribeNative(this.bundle);

  final CohereTranscribeIsolateManager _manager =
      CohereTranscribeIsolateManager();
  Future<void> _pending = Future<void>.value();

  @override
  final CohereTranscribeBundle bundle;

  @override
  Future<String> doInference(
    Uint8List bytes, {
    String language = 'auto',
    CohereTranscribeMode mode = CohereTranscribeMode.clean,
  }) {
    final samples = bytes.toAudioFloat32List();
    return _enqueue(() async {
      await _manager.start(bundle);
      return _manager.transcribe(samples, language: language, mode: mode.name);
    });
  }

  @override
  Future<void> close() => _enqueue(_manager.close);

  /// Runs one transcription at a time; each one uses the decoder caches.
  Future<T> _enqueue<T>(Future<T> Function() operation) {
    final result = _pending.then((_) => operation());
    _pending = result.then<void>((_) {}, onError: (_, _) {});
    return result;
  }
}
