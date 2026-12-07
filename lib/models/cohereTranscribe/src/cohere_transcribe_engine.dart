import 'dart:typed_data';

import 'cohere_transcribe_features.dart';
import 'cohere_transcribe_manifest.dart';
import 'cohere_transcribe_tokenizer.dart';

/// Runs the three graphs of a Cohere Transcribe bundle. The backend keeps
/// the encoder mask and the attention caches between calls.
abstract interface class CohereTranscribeOnnxBackend {
  /// Runs the encoder and the cross-attention cache initializer on
  /// [features], `[frames, bins]`, of which the first [validFrames] are
  /// audio. Resets the decoder's self-attention caches.
  Future<void> encode(Float32List features, int frames, int validFrames);

  /// Runs the decoder on [token] and returns the logits of the next token.
  Future<Float32List> decode(int token);

  Future<void> close();
}

/// Feature extraction, chunking and greedy decoding, as in the bundle's
/// FORMAT.md.
final class CohereTranscribeEngine {
  CohereTranscribeEngine(
    this._backend, {
    required this.manifest,
    required this.tokenizer,
    required this.frontend,
  });

  /// An engine from the contents of a bundle's `manifest.json`,
  /// `tokenizer.json` and `frontend.f32`.
  factory CohereTranscribeEngine.parse(
    CohereTranscribeOnnxBackend backend, {
    required String manifestJson,
    required String tokenizerJson,
    required Uint8List frontendBytes,
  }) {
    final manifest = CohereTranscribeManifest.parse(manifestJson);
    return CohereTranscribeEngine(
      backend,
      manifest: manifest,
      tokenizer: CohereTranscribeTokenizer.parse(tokenizerJson),
      frontend: CohereTranscribeFrontend.parse(
        frontendBytes,
        manifest.featureBins,
      ),
    );
  }

  final CohereTranscribeOnnxBackend _backend;
  final CohereTranscribeManifest manifest;
  final CohereTranscribeTokenizer tokenizer;
  final CohereTranscribeFrontend frontend;

  Future<void> close() => _backend.close();

  /// Transcribes 16 kHz mono [samples]. [language] is a code from the
  /// manifest's prompts, or `auto`. [mode] is `verbatim` or `clean`.
  Future<String> transcribe(
    Float32List samples, {
    required String language,
    required String mode,
  }) async {
    final prompt = manifest.prompt(language, mode);
    final texts = <String>[];
    for (final chunk in cohereTranscribeChunks(
      samples,
      maxChunk: manifest.maxChunkSamples,
      searchSamples: manifest.boundarySearchSamples,
      energyWindow: manifest.energyWindowSamples,
    )) {
      texts.add(tokenizer.decode(await transcribeTokens(chunk, prompt)));
    }
    return cohereTranscribeJoinChunks(texts, language);
  }

  /// The generated token IDs for one chunk, without the prompt and the end
  /// token.
  Future<List<int>> transcribeTokens(
    Float32List chunk,
    List<int> prompt,
  ) async {
    if (chunk.length > manifest.maxChunkSamples) {
      throw ArgumentError.value(chunk.length, 'chunk.length', 'Too long');
    }
    final frames = CohereTranscribeFrontend.frames(chunk.length);
    final features = frontend.logMel(chunk, preemphasis: manifest.preemphasis);
    await _backend.encode(features, frames, frames - 1);

    late Float32List logits;
    for (final token in prompt) {
      logits = await _backend.decode(token);
    }
    final generated = <int>[];
    while (prompt.length + generated.length < manifest.maxLength) {
      final next = _argmax(logits);
      if (next == manifest.eosTokenId) break;
      generated.add(next);
      if (prompt.length + generated.length >= manifest.maxLength) break;
      logits = await _backend.decode(next);
    }
    return generated;
  }
}

int _argmax(Float32List values) {
  var best = 0;
  var bestValue = values[0];
  for (var i = 1; i < values.length; i++) {
    if (values[i] > bestValue) {
      bestValue = values[i];
      best = i;
    }
  }
  return best;
}
