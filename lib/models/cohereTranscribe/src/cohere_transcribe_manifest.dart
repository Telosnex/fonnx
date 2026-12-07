import 'dart:convert';

/// The parts of a Cohere Transcribe bundle's `manifest.json` that inference
/// uses. The bundle's FORMAT.md describes the file.
final class CohereTranscribeManifest {
  CohereTranscribeManifest._({
    required this.sampleRate,
    required this.featureBins,
    required this.fftSize,
    required this.windowSize,
    required this.hopSize,
    required this.preemphasis,
    required this.maxChunkSamples,
    required this.boundarySearchSamples,
    required this.energyWindowSamples,
    required this.eosTokenId,
    required this.maxLength,
    required this.prompts,
  });

  factory CohereTranscribeManifest.parse(String json) {
    final m = jsonDecode(json) as Map<String, dynamic>;
    if (m['schema_version'] != 1 ||
        m['architecture'] != 'encoder-cached-decoder') {
      throw FormatException(
        'Unsupported Cohere Transcribe manifest: schema '
        '${m['schema_version']}, architecture ${m['architecture']}',
      );
    }
    final prompts = <String, Map<String, List<int>>>{};
    for (final MapEntry(key: language, value: modes)
        in (m['prompts'] as Map<String, dynamic>).entries) {
      prompts[language] = {
        for (final MapEntry(key: mode, value: ids)
            in (modes as Map<String, dynamic>).entries)
          mode: List<int>.unmodifiable((ids as List).cast<int>()),
      };
    }
    final manifest = CohereTranscribeManifest._(
      sampleRate: m['sample_rate'] as int,
      featureBins: m['feature_bins'] as int,
      fftSize: m['fft_size'] as int,
      windowSize: m['window_size'] as int,
      hopSize: m['hop_size'] as int,
      preemphasis: (m['preemphasis'] as num).toDouble(),
      maxChunkSamples: m['max_chunk_samples'] as int,
      boundarySearchSamples: m['boundary_search_samples'] as int,
      energyWindowSamples: m['energy_window_samples'] as int,
      eosTokenId: m['eos_token_id'] as int,
      maxLength: m['max_length'] as int,
      prompts: Map.unmodifiable(prompts),
    );
    // The frontend (cohere_transcribe_features.dart) is written for these.
    if (manifest.sampleRate != 16000 ||
        manifest.fftSize != 512 ||
        manifest.windowSize != 400 ||
        manifest.hopSize != 160) {
      throw const FormatException('Unsupported Cohere Transcribe frontend');
    }
    return manifest;
  }

  final int sampleRate;
  final int featureBins;
  final int fftSize;
  final int windowSize;
  final int hopSize;
  final double preemphasis;
  final int maxChunkSamples;
  final int boundarySearchSamples;
  final int energyWindowSamples;
  final int eosTokenId;
  final int maxLength;

  /// Prompt token IDs by language code (or `auto`), then mode
  /// (`verbatim` or `clean`).
  final Map<String, Map<String, List<int>>> prompts;

  List<int> prompt(String language, String mode) {
    final byMode = prompts[language];
    if (byMode == null) {
      throw ArgumentError.value(
        language,
        'language',
        'Not one of ${prompts.keys.join(', ')}',
      );
    }
    final ids = byMode[mode];
    if (ids == null) {
      throw ArgumentError.value(
        mode,
        'mode',
        'Not one of ${byMode.keys.join(', ')}',
      );
    }
    return ids;
  }
}
