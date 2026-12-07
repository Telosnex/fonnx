import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fonnx/src/power_spectrum.dart';

const _kFftSize = 512;
const _kWindowSize = 400;
const _kHopSize = 160;
const _kSpectrumBins = _kFftSize ~/ 2 + 1;
// log(x + 2^-24).
const _kLogGuard = 5.9604644775390625e-8;
const _kStdGuard = 1e-5;

/// The tables of a bundle's `frontend.f32`: a 400-sample Hann window, then a
/// mel-filter matrix of [bins] rows × 257 columns, all little-endian float32.
final class CohereTranscribeFrontend {
  CohereTranscribeFrontend._(this.bins, this._window, this._filters);

  factory CohereTranscribeFrontend.parse(Uint8List bytes, int bins) {
    final expected = (_kWindowSize + bins * _kSpectrumBins) * 4;
    if (bytes.length != expected) {
      throw FormatException(
        'frontend.f32 has ${bytes.length} bytes, expected $expected',
      );
    }
    final data = ByteData.sublistView(bytes);
    // The 400-sample window, centered in the 512-sample FFT frame.
    final window = Float64List(_kFftSize);
    const offset = (_kFftSize - _kWindowSize) ~/ 2;
    for (var i = 0; i < _kWindowSize; i++) {
      window[offset + i] = data.getFloat32(i * 4, Endian.little);
    }
    final filters = Float64List(bins * _kSpectrumBins);
    for (var i = 0; i < filters.length; i++) {
      filters[i] = data.getFloat32((_kWindowSize + i) * 4, Endian.little);
    }
    return CohereTranscribeFrontend._(bins, window, filters);
  }

  final int bins;
  final Float64List _window;
  final Float64List _filters;

  /// The number of feature frames for [samples] samples: the valid frames,
  /// one per 10 ms hop, plus one padded frame.
  static int frames(int samples) => samples ~/ _kHopSize + 1;

  /// Log-mel features of 16 kHz mono [samples], `[frames, bins]` row-major.
  ///
  /// Preemphasis 0.97, a centered 512-point STFT with a hop of 160, the
  /// power spectrum, the mel filters, `log(x + 2^-24)`, then each bin is
  /// normalized over the valid frames (mean 0, sample standard deviation
  /// plus 1e-5). The last, padded frame is zero.
  ///
  /// The reference frontend adds dither with a standard deviation of 1e-5.
  /// This one does not; on speech the difference is far below 16-bit PCM
  /// quantization.
  Float32List logMel(Float32List samples, {double preemphasis = 0.97}) {
    final total = frames(samples.length);
    final valid = total - 1;
    const half = _kFftSize ~/ 2;
    final signal = Float64List(samples.length + _kFftSize);
    for (var i = 0; i < samples.length; i++) {
      final previous = i == 0 ? 0.0 : samples[i - 1] * preemphasis;
      signal[half + i] = samples[i] - previous;
    }

    final output = Float32List(total * bins);
    final fft = PowerSpectrum512();
    final power = Float64List(_kSpectrumBins);
    for (var t = 0; t < valid; t++) {
      fft.power(signal, t * _kHopSize, _window, power);
      for (var mel = 0; mel < bins; mel++) {
        final row = mel * _kSpectrumBins;
        var sum = 0.0;
        for (var k = 0; k < _kSpectrumBins; k++) {
          final weight = _filters[row + k];
          if (weight != 0) sum += weight * power[k];
        }
        output[t * bins + mel] = math.log(sum + _kLogGuard);
      }
    }

    for (var mel = 0; mel < bins; mel++) {
      var mean = 0.0;
      for (var t = 0; t < valid; t++) {
        mean += output[t * bins + mel];
      }
      mean /= math.max(valid, 1);
      var squares = 0.0;
      for (var t = 0; t < valid; t++) {
        final d = output[t * bins + mel] - mean;
        squares += d * d;
      }
      final std = math.sqrt(squares / math.max(valid - 1, 1)) + _kStdGuard;
      for (var t = 0; t < valid; t++) {
        output[t * bins + mel] = (output[t * bins + mel] - mean) / std;
      }
    }
    return output;
  }
}

/// Splits [samples] into chunks of at most [maxChunk] samples, as the
/// reference feature extractor does (`_split_audio_chunks_energy` in
/// Transformers' `feature_extraction_cohere_asr.py`).
///
/// Audio of at most [maxChunk] samples is one chunk. Otherwise each cut is
/// at the start of the quietest [energyWindow]-sample window in the last
/// [searchSamples] samples before the limit. The windows do not overlap,
/// and the first of equally quiet windows wins. The window that ends at
/// the limit is not searched; the reference skips it too.
List<Float32List> cohereTranscribeChunks(
  Float32List samples, {
  required int maxChunk,
  required int searchSamples,
  required int energyWindow,
}) => [
  for (final range in cohereTranscribeChunkRanges(
    samples,
    maxChunk: maxChunk,
    searchSamples: searchSamples,
    energyWindow: energyWindow,
  ))
    Float32List.sublistView(samples, range.start, range.end),
];

/// Where [cohereTranscribeChunks] cuts: sample offsets into [samples].
List<CohereTranscribeChunkRange> cohereTranscribeChunkRanges(
  Float32List samples, {
  required int maxChunk,
  required int searchSamples,
  required int energyWindow,
}) {
  final total = samples.length;
  if (total <= maxChunk) return [CohereTranscribeChunkRange(0, total)];
  final ranges = <CohereTranscribeChunkRange>[];
  var start = 0;
  while (start < total) {
    if (start + maxChunk >= total) {
      ranges.add(CohereTranscribeChunkRange(start, total));
      break;
    }
    final searchStart = math.max(start, start + maxChunk - searchSamples);
    final searchEnd = start + maxChunk;
    final cut = _quietestWindowStart(
      samples,
      searchStart,
      searchEnd,
      energyWindow,
    ).clamp(start + 1, total);
    ranges.add(CohereTranscribeChunkRange(start, cut));
    start = cut;
  }
  return ranges;
}

int _quietestWindowStart(Float32List samples, int start, int end, int window) {
  final length = end - start;
  if (length <= window) return (start + end) ~/ 2;
  var best = start;
  var bestEnergy = double.infinity;
  // Windows start before `length - window`, so the last full one is
  // skipped, as in the reference.
  for (var offset = 0; offset < length - window; offset += window) {
    var energy = 0.0;
    for (var i = start + offset; i < start + offset + window; i++) {
      energy += samples[i] * samples[i];
    }
    if (energy < bestEnergy) {
      bestEnergy = energy;
      best = start + offset;
    }
  }
  return best;
}

/// Samples `[start, end)` of the audio.
final class CohereTranscribeChunkRange {
  const CohereTranscribeChunkRange(this.start, this.end);

  final int start;
  final int end;

  @override
  bool operator ==(Object other) =>
      other is CohereTranscribeChunkRange &&
      other.start == start &&
      other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => '[$start, $end)';
}

/// Joins chunk transcripts as the reference processor's `decode` does:
/// without a space for Chinese and Japanese, with one otherwise. For
/// `auto`, a text is Chinese or Japanese if most of its letters are Han
/// characters or kana.
String cohereTranscribeJoinChunks(List<String> texts, String language) {
  final parts = [
    for (final text in texts)
      if (text.trim().isNotEmpty) text.trim(),
  ];
  final unspaced = parts.join();
  final noSpaces =
      language == 'zh' ||
      language == 'ja' ||
      (language == 'auto' && _isMostlyChineseOrJapanese(unspaced));
  return noSpaces ? unspaced : parts.join(' ');
}

bool _isMostlyChineseOrJapanese(String text) {
  var letters = 0;
  var han = 0;
  for (final rune in text.runes) {
    if (!_kLetter.hasMatch(String.fromCharCode(rune))) continue;
    letters++;
    if (_isChineseOrJapanese(rune)) han++;
  }
  return 2 * han > letters;
}

final _kLetter = RegExp(r'\p{L}', unicode: true);

bool _isChineseOrJapanese(int c) =>
    (c >= 0x4E00 && c <= 0x9FFF) ||
    (c >= 0x3400 && c <= 0x4DBF) ||
    (c >= 0x20000 && c <= 0x2A6DF) ||
    (c >= 0x2A700 && c <= 0x2B73F) ||
    (c >= 0x2B740 && c <= 0x2B81F) ||
    (c >= 0x2B820 && c <= 0x2CEAF) ||
    (c >= 0xF900 && c <= 0xFAFF) ||
    (c >= 0x2F800 && c <= 0x2FA1F) ||
    (c >= 0x3040 && c <= 0x30FF) ||
    (c >= 0x31F0 && c <= 0x31FF) ||
    (c >= 0xFF66 && c <= 0xFF9F);
