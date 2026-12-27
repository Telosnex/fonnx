import 'dart:typed_data';

import 'package:fonnx/extensions/uint8list.dart';
import 'package:fonnx/models/whisper/whisper.dart';
import 'package:fonnx/models/whisper/whisper_isolate.dart';

Whisper getWhisper(WhisperBundle bundle, {void Function()? onClose}) =>
    WhisperNative(bundle, onClose: onClose);

class WhisperNative implements Whisper {
  WhisperNative(this.bundle, {void Function()? onClose}) : _onClose = onClose;

  final void Function()? _onClose;

  final WhisperIsolateManager _manager = WhisperIsolateManager();
  Future<void> _pending = Future<void>.value();
  Future<void>? _closing;

  @override
  final WhisperBundle bundle;

  @override
  Future<String> doInference(Uint8List bytes) {
    if (_closing != null) {
      return Future.error(StateError('Whisper is closed: $bundle'));
    }
    final samples = bytes.toAudioFloat32List();
    return _enqueue(() async {
      await _manager.start(bundle);
      return _manager.transcribe(samples);
    });
  }

  @override
  Future<void> close() {
    final closing = _closing;
    if (closing != null) return closing;
    _onClose?.call();
    return _closing = _enqueue(_manager.close);
  }

  /// Runs one transcription at a time; each one uses the whole cache.
  Future<T> _enqueue<T>(Future<T> Function() operation) {
    final result = _pending.then((_) => operation());
    _pending = result.then<void>((_) {}, onError: (_, _) {});
    return result;
  }
}
