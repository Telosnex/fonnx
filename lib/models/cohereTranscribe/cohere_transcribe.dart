import 'dart:typed_data';

import 'cohere_transcribe_none.dart'
    if (dart.library.io) 'cohere_transcribe_native.dart'
    if (dart.library.js_interop) 'cohere_transcribe_web.dart';

/// How Cohere Transcribe writes the transcript. Both use the same weights;
/// the prompt selects the mode.
enum CohereTranscribeMode {
  /// What was said, including fillers and false starts.
  verbatim,

  /// Readable text without fillers and false starts.
  clean,
}

/// The languages that Cohere Transcribe 2.0 takes in its prompt.
const kCohereTranscribeLanguages = [
  'ar', 'de', 'el', 'en', 'es', 'fr', 'it', //
  'ja', 'ko', 'nl', 'pl', 'pt', 'vi', 'zh', //
];

/// A restored Cohere Transcribe bundle in [directory]: `manifest.json`,
/// `model_io.json`, `tokenizer.json`, `frontend.f32`, and `encoder/`,
/// `cache_init/` and `decoder/`, each with `model.onnx` and
/// `model.onnx.data`. `tool/cohere_transcribe/unpack.dart` makes one from
/// the Hugging Face download.
final class CohereTranscribeBundle {
  const CohereTranscribeBundle(this.directory);

  final String directory;

  @override
  bool operator ==(Object other) =>
      other is CohereTranscribeBundle && other.directory == directory;

  @override
  int get hashCode => directory.hashCode;

  @override
  String toString() => 'CohereTranscribeBundle($directory)';
}

/// Speech-to-text with Cohere Transcribe 2.0 (nano or full), ONNX exports
/// with 4-bit MatMul weights, on native platforms and web.
///
/// On web, ORT uses threads only on a cross-origin isolated page. Without
/// them nano decodes at about half of real time; with 4 threads, about 9
/// times real time.
abstract class CohereTranscribe {
  static final _instances = <CohereTranscribeBundle, CohereTranscribe>{};

  CohereTranscribeBundle get bundle;

  /// Returns the one instance for [bundle]. It loads the model on first use.
  static CohereTranscribe load(CohereTranscribeBundle bundle) {
    if (bundle.directory.trim().isEmpty) {
      throw ArgumentError.value(bundle, 'bundle', 'Directory is empty');
    }
    return _instances[bundle] ??= getCohereTranscribe(bundle);
  }

  /// Transcribes [bytes]: 16-bit little-endian PCM, mono, 16 kHz. Audio
  /// longer than 35 seconds is cut into chunks at quiet points.
  ///
  /// [language] is one of [kCohereTranscribeLanguages], or `auto` to let
  /// the model detect it.
  Future<String> doInference(
    Uint8List bytes, {
    String language = 'auto',
    CohereTranscribeMode mode = CohereTranscribeMode.clean,
  });

  Future<void> close();
}
