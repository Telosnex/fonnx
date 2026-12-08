import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fonnx/extensions/uint8list.dart';
import 'package:fonnx/models/cohereTranscribe/cohere_transcribe.dart';
import 'package:fonnx/models/cohereTranscribe/cohere_transcribe_native.dart';
import 'package:fonnx/models/cohereTranscribe/src/cohere_transcribe_features.dart';
import 'package:fonnx/models/cohereTranscribe/src/cohere_transcribe_tokenizer.dart';
import 'package:test/test.dart';

import '../../tool/cohere_transcribe/onnx_external_data.dart';
import '../../tool/cohere_transcribe/onnx_model_io.dart';

const _kDirectory = 'example/assets/models/cohereTranscribe';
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
  final bundle = CohereTranscribeBundle.inDirectory(
    CohereTranscribeModel.nano,
    _kDirectory,
  );
  final largeBundle = CohereTranscribeBundle.inDirectory(
    CohereTranscribeModel.large,
    _kDirectory,
  );

  group('tokenizer', () {
    test('skips special tokens, joins pieces and byte fallback', () {
      final tokenizer = CohereTranscribeTokenizer.parse(
        File(bundle[CohereTranscribeFile.tokenizer]).readAsStringSync(),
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
    });
  });

  group('bundle', () {
    test('inDirectory names every file', () {
      expect(bundle.paths.values.map((path) => path.split('/').last), [
        'cohere_transcribe_2_nano_encoder.onnx',
        'cohere_transcribe_2_nano_encoder.onnx.data',
        'cohere_transcribe_2_nano_cache_init.onnx',
        'cohere_transcribe_2_nano_cache_init.onnx.data',
        'cohere_transcribe_2_nano_decoder.onnx',
        'cohere_transcribe_2_nano_decoder.onnx.data',
        'cohere_transcribe_2_nano_manifest.json',
        'cohere_transcribe_2_nano_model_io.json',
        'cohere_transcribe_2_nano_tokenizer.json',
        'cohere_transcribe_2_nano_frontend.f32',
      ]);
      expect(CohereTranscribeModel.nano.fileNames, hasLength(10));
      expect(
        CohereTranscribeModel.large.fileNames,
        everyElement(startsWith('cohere_transcribe_2_large_')),
      );
      expect(CohereTranscribeModel.nano.runsOnWeb, isTrue);
      expect(CohereTranscribeModel.large.runsOnWeb, isFalse);
    });

    test('needs every file', () {
      expect(
        () => CohereTranscribeBundle.files(CohereTranscribeModel.nano, {
          CohereTranscribeFile.encoder: 'a.onnx',
        }),
        throwsArgumentError,
      );
    });

    test('native needs the weights next to their graph', () async {
      final moved = CohereTranscribeBundle.files(CohereTranscribeModel.nano, {
        ...bundle.paths,
        CohereTranscribeFile.decoderData: '/elsewhere/decoder.onnx.data',
      });
      final native = CohereTranscribeNative(moved);
      await expectLater(
        native.doInference(Uint8List(3200)),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            contains('cohere_transcribe_2_nano_decoder.onnx.data'),
          ),
        ),
      );
      await native.close();
    });

    test('each graph names its weights file', () {
      for (final graph in ['encoder', 'cache_init', 'decoder']) {
        final model = File(
          '$_kDirectory/cohere_transcribe_2_nano_$graph.onnx',
        ).readAsBytesSync();
        // Renaming to the same name changes no byte and counts the tensors.
        final same = renameExternalData(
          model,
          from: 'cohere_transcribe_2_nano_$graph.onnx.data',
          to: 'cohere_transcribe_2_nano_$graph.onnx.data',
        );
        expect(same.bytes, model);
        expect(same.tensors, greaterThan(0));
      }
    });
  });

  test('onnxModelIo reads what whisperian wrote in model_io.json', () {
    final expected = File(
      bundle[CohereTranscribeFile.modelIo],
    ).readAsStringSync();
    final io = jsonDecode(expected) as Map<String, dynamic>;
    for (final graph in ['encoder', 'cache_init', 'decoder']) {
      final model = File(
        '$_kDirectory/cohere_transcribe_2_nano_$graph.onnx',
      ).readAsBytesSync();
      expect(jsonEncode(onnxModelIo(model)), jsonEncode(io[graph]));
    }
  });

  group('renameExternalData', () {
    // A ModelProto with a graph (7) with one initializer (5): a TensorProto
    // with a name (8) and external_data (13) entries location and offset.
    Uint8List message(int field, List<int> body) =>
        Uint8List.fromList([field << 3 | 2, body.length, ...body]);
    List<int> text(int field, String value) =>
        message(field, utf8.encode(value));
    Uint8List model(String location) => message(
      7,
      message(5, [
        ...text(8, 'w'),
        ...message(13, [...text(1, 'location'), ...text(2, location)]),
        ...message(13, [...text(1, 'offset'), ...text(2, '0')]),
      ]),
    ).sublist(0);

    test('changes the location of each tensor', () {
      final renamed = renameExternalData(
        model('model.onnx.data'),
        from: 'model.onnx.data',
        to: 'a_longer_name.onnx.data',
      );
      expect(renamed.tensors, 1);
      expect(renamed.bytes, model('a_longer_name.onnx.data'));
    });

    test('rejects a model whose tensors name another file', () {
      expect(
        () => renameExternalData(
          model('other.data'),
          from: 'model.onnx.data',
          to: 'x.data',
        ),
        throwsFormatException,
      );
    });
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
      nano = CohereTranscribeNative(bundle);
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
  });

  group('large', tags: 'large_model', () {
    late CohereTranscribe large;
    setUpAll(() => large = CohereTranscribeNative(largeBundle));
    tearDownAll(() => large.close());

    Future<String> run(
      String path, {
      String language = 'auto',
      CohereTranscribeMode mode = CohereTranscribeMode.clean,
    }) async => large.doInference(
      await File(path).readAsBytes(),
      language: language,
      mode: mode,
    );

    test('each graph names its weights file', () {
      for (final graph in ['encoder', 'cache_init', 'decoder']) {
        final name = 'cohere_transcribe_2_large_$graph.onnx';
        final model = File('$_kDirectory/$name').readAsBytesSync();
        final same = renameExternalData(
          model,
          from: '$name.data',
          to: '$name.data',
        );
        expect(same.bytes, model);
      }
    });

    test('rain in Spain', () async {
      expect(
        await run(_kRain, language: 'en'),
        'The rain in Spain falls mainly on the plain.',
      );
    });

    test('English then Spanish', () async {
      expect(
        await run(_kTalkOver),
        'How are you doing? Estoy bien, gracias. No, really. Okay.',
      );
    });

    test('45 s in two chunks', () async {
      // The reference is nano's; large differs only in commas and the end.
      final text = await run(
        _kObama,
        language: 'en',
        mode: CohereTranscribeMode.verbatim,
      );
      expect(text, startsWith('This week, I traveled to Chicago'));
      expect(text, contains('kept me going. Every day, I learned from you.'));
      expect(text, contains('the goodness, the resilience, and the hope'));
    });
  });
}
