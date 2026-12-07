import 'dart:io';
import 'dart:typed_data';

import 'package:fonnx/extensions/uint8list.dart';
import 'package:fonnx/models/cohereTranscribe/cohere_transcribe.dart';
import 'package:fonnx/models/cohereTranscribe/cohere_transcribe_native.dart';
import 'package:fonnx/models/cohereTranscribe/src/cohere_transcribe_features.dart';
import 'package:fonnx/models/cohereTranscribe/src/cohere_transcribe_tokenizer.dart';
import 'package:test/test.dart';

const _kNano = 'example/assets/models/cohereTranscribe/nano';
const _kRain = 'test/data/audio_sample_ac1_ar16000.pcm';
const _kWoodchuck = 'test/data/woodchuck_ac1_ar16000.pcm';
const _kBeijing = 'test/data/what_time_is_it_in_beijing_ac1_ar16000.pcm';
const _kTalkOver = 'test/data/talkovergpt.pcm';

/// Barack Obama's weekly address of 2017-01-14, the first 45 s: a work of
/// the US government, in the public domain. From
/// hf-internal-testing/dummy-audio-samples (obama_first_45_secs.mp3), as
/// 16 kHz mono PCM made with `ffmpeg -ac 1 -ar 16000 -f s16le`.
const _kObama = 'test/data/obama_first_45_secs_ac1_ar16000.pcm';

/// Transformers' expected transcript of [_kObama] for Cohere Transcribe 2.0
/// (`tests/fixtures/cohere_asr_v2/expected_long_audio.json`, verbatim,
/// English): two chunks, cut between "going." and "Every".
const _kObamaReference =
    "This week, I traveled to Chicago to deliver my final farewell address "
    'to the nation, following in the tradition of presidents before me. It '
    "was an opportunity to say thank you. Whether we've seen eye to eye or "
    'rarely agreed at all, my conversations with you, the American people, '
    'in living rooms and schools, at farms and on factory floors, at diners '
    'and on distant military outposts, all these conversations are what '
    'have kept me honest, kept me inspired, and kept me going. Every day I '
    'learned from you. You made me a better president and you made me a '
    "better man. Over the course of these eight years, I've seen the "
    'goodness, the resilience, and the hope of the American.';

void main() {
  final hasNano = File('$_kNano/encoder/model.onnx.data').existsSync();
  final skipNano = hasNano
      ? false
      : 'Run tool/cohere_transcribe/unpack.dart into $_kNano';

  group('tokenizer', () {
    test('skips special tokens, joins pieces and byte fallback', () {
      final tokenizer = CohereTranscribeTokenizer.parse(
        File('$_kNano/tokenizer.json').readAsStringSync(),
      );
      final ids = <int>[];
      int id(String piece) {
        for (var i = 0; i < tokenizer.vocabularySize; i++) {
          if (tokenizer.piece(i) == piece) return i;
        }
        throw StateError(piece);
      }

      ids
        ..add(id('<|startoftranscript|>'))
        ..add(id('▁'))
        // "é" as UTF-8 byte fallback: C3 A9.
        ..add(id('<0xC3>'))
        ..add(id('<0xA9>'))
        ..add(id('<|endoftext|>'));
      expect(tokenizer.decode(ids), 'é');
    }, skip: skipNano);
  });

  group('chunks', () {
    List<CohereTranscribeChunkRange> ranges(Float32List samples) =>
        cohereTranscribeChunkRanges(
          samples,
          maxChunk: 100,
          searchSamples: 50,
          energyWindow: 10,
        );

    test('audio up to the limit is one chunk', () {
      expect(ranges(Float32List(100)), [
        const CohereTranscribeChunkRange(0, 100),
      ]);
    });

    test('cuts at the start of the quietest window', () {
      // Search [50, 100) in windows of 10 that start at 50, 60, 70, 80.
      final samples = Float32List(250)..fillRange(0, 250, 0.5);
      samples.fillRange(73, 83, 0);
      expect(ranges(samples), [
        // 70..80 holds 7 quiet samples, 80..90 holds 3.
        const CohereTranscribeChunkRange(0, 70),
        // No quiet window after that: the first one searched wins.
        const CohereTranscribeChunkRange(70, 120),
        const CohereTranscribeChunkRange(120, 170),
        const CohereTranscribeChunkRange(170, 250),
      ]);
    });

    test('the first of equally quiet windows wins', () {
      final samples = Float32List(150)..fillRange(0, 150, 0.5);
      samples.fillRange(50, 100, 0);
      expect(ranges(samples).first, const CohereTranscribeChunkRange(0, 50));
    });

    test('does not search the window that ends at the limit', () {
      final samples = Float32List(150)..fillRange(0, 150, 0.5);
      samples.fillRange(90, 100, 0);
      // 90..100 is skipped, as in the reference; all others tie.
      expect(ranges(samples).first, const CohereTranscribeChunkRange(0, 50));
    });

    test('joins with spaces, or none for Chinese and Japanese', () {
      expect(cohereTranscribeJoinChunks([' a. ', '', 'b.'], 'en'), 'a. b.');
      expect(cohereTranscribeJoinChunks(['你好。', '世界。'], 'zh'), '你好。世界。');
      expect(cohereTranscribeJoinChunks(['你好。', '世界。'], 'auto'), '你好。世界。');
      expect(
        cohereTranscribeJoinChunks(['Hola.', 'Adiós.'], 'auto'),
        'Hola. Adiós.',
      );
    });
  });

  group('nano', () {
    late CohereTranscribe nano;
    setUpAll(() {
      nano = CohereTranscribeNative(const CohereTranscribeBundle(_kNano));
    });
    tearDownAll(() => nano.close());

    Future<String> run(
      String path, {
      String language = 'auto',
      CohereTranscribeMode mode = CohereTranscribeMode.clean,
    }) async {
      final bytes = await File(path).readAsBytes();
      final sw = Stopwatch()..start();
      final text = await nano.doInference(
        bytes,
        language: language,
        mode: mode,
      );
      final seconds = bytes.length / 32000;
      print(
        '$path [$language/${mode.name}] '
        '${seconds.toStringAsFixed(1)} s audio in ${sw.elapsedMilliseconds} ms: '
        '$text',
      );
      return text;
    }

    test('rain in Spain', () async {
      expect(
        await run(_kRain, language: 'en'),
        matches(
          RegExp(
            r'rain in Spain falls mainly on the plain',
            caseSensitive: false,
          ),
        ),
      );
    });

    test('woodchuck', () async {
      expect((await run(_kWoodchuck)).toLowerCase(), contains('woodchuck'));
    });

    test('Beijing, verbatim', () async {
      expect(
        (await run(
          _kBeijing,
          mode: CohereTranscribeMode.verbatim,
        )).toLowerCase(),
        contains('beijing'),
      );
    });

    test('English then Spanish', () async {
      expect((await run(_kTalkOver)).toLowerCase(), contains('are you doing'));
    });

    test('45 s in two chunks, as the Transformers reference', () async {
      final samples = (await File(_kObama).readAsBytes()).toAudioFloat32List();
      expect(
        cohereTranscribeChunkRanges(
          samples,
          maxChunk: 560000,
          searchSamples: 80000,
          energyWindow: 1600,
        ),
        // 32.7 s: after "going." (ends 32.32 s), before "Every" (33.18 s).
        [
          const CohereTranscribeChunkRange(0, 523200),
          const CohereTranscribeChunkRange(523200, 720000),
        ],
      );
      expect(
        await run(_kObama, language: 'en', mode: CohereTranscribeMode.verbatim),
        _kObamaReference,
      );
    });

    test('rejects an unknown language', () async {
      await expectLater(
        nano.doInference(Uint8List(3200), language: 'xx'),
        throwsArgumentError,
      );
    });
  }, skip: skipNano);
}
