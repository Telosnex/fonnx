@TestOn('browser')
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:fonnx/fonnx.dart';
import 'package:fonnx/models/minilml6v2/mini_lm_l6_v2.dart';
import 'package:fonnx/models/minishLab/minish_lab.dart';
import 'package:fonnx/models/msmarcoMiniLmL6V3/msmarco_mini_lm_l6_v3.dart';
import 'package:fonnx/models/sileroVad/silero_vad.dart';
import 'package:fonnx/src/web_loader.dart';
import 'package:fonnx/src/web_runtime.g.dart';

/// Runs every FONNX web model through its public API in the browser, on the
/// web runtime files in lib/web/ (kiln ADR 002 D13). Install the
/// generated files first: `dart run kiln:web install-dev`.
///
/// The test server serves test/ at the root, so the models come from the
/// test/web_models link to example/assets/models (run
/// tool/fetch_hf_models.dart first).
void main() {
  setUpAll(() => FonnxWeb.runtimeUri = Uri.parse('packages/fonnx/web/'));

  test('the URL of each runtime file has the webVersion query', () {
    expect(
      fonnxWebModuleUrl(
        'whisper_init.js',
        baseUri: 'https://a.b/app/x.html',
      ).toString(),
      'https://a.b/app/packages/fonnx/web/whisper_init.js?v=$webRuntimeVersion',
    );
  });

  test('Magika', () async {
    final type = await Magika.load(
      'web_models/magika/magika.onnx',
    ).getType(await _bytes('data/magika/basic/code.c'));
    expect(type, MagikaType.c);
  });

  test('Whisper', () async {
    final whisper = Whisper.load(WhisperBundle.tiny('web_models/whisper'));
    final rain = await _bytes('data/audio_sample_ac1_ar16000.pcm');
    expect(
      await whisper.doInference(rain),
      'The rain in Spain falls mainly on the plane.',
    );
    // Speech at 0 s, and a cache reorder on most steps: the beam search must
    // match native.
    final talk = await _bytes('data/talkovergpt.pcm');
    final clip = BytesBuilder(copy: false);
    for (var i = 0; i < 3; i++) {
      clip
        ..add(rain)
        ..add(talk);
    }
    final transcript = await whisper.doInference(
      Uint8List.sublistView(clip.takeBytes(), 0, 28 * 32000),
    );
    expect(transcript, startsWith('The rain in Spain falls mainly'));
    expect(transcript, contains('How are you doing?'));
    await whisper.close();
  });

  test('Whisper close lets another bundle load', () async {
    const text = 'The rain in Spain falls mainly on the plane.';
    final rain = await _bytes('data/audio_sample_ac1_ar16000.pcm');
    final tiny = WhisperBundle.tiny('web_models/whisper');
    // The same files at another URL, because base is not in CI.
    final other = WhisperBundle.tiny('web_models/../web_models/whisper');

    final unused = Whisper.load(other);
    await unused.close();
    await expectLater(unused.doInference(rain), throwsStateError);

    for (final bundle in [tiny, other, tiny]) {
      final whisper = Whisper.load(bundle);
      final different = bundle == tiny ? other : tiny;
      expect(() => Whisper.load(different), throwsStateError);
      final transcript = whisper.doInference(rain);
      // During the transcription.
      final closing = whisper.close();
      await expectLater(whisper.doInference(rain), throwsStateError);
      expect(await transcript, text);
      await closing;
    }
  });

  test('NemoAsr', () async {
    final asr = NemoAsr.load(
      NemoAsrBundle.fastConformerCtcMultilingual('web_models/nemoAsr'),
    );
    expect(
      await asr.doInference(await _bytes('data/audio_sample_ac1_ar16000.pcm')),
      'The rain in Spain falls mainly on the plain.',
    );
    final transcript = await asr.doInference(
      await _bytes('data/talkovergpt.pcm'),
    );
    expect(transcript, contains('are you doing'));
    expect(transcript, contains('como'));
  });

  test('Cohere Transcribe large is native only', () {
    expect(
      () => CohereTranscribe.load(
        CohereTranscribeBundle.inDirectory(
          CohereTranscribeModel.large,
          'web_models/cohereTranscribe',
        ),
      ),
      throwsUnsupportedError,
    );
  });

  test('Cohere Transcribe nano', () async {
    final nano = CohereTranscribe.load(
      CohereTranscribeBundle.inDirectory(
        CohereTranscribeModel.nano,
        'web_models/cohereTranscribe',
      ),
    );
    expect(
      await nano.doInference(
        await _bytes('data/audio_sample_ac1_ar16000.pcm'),
        language: 'en',
      ),
      'The rain in Spain falls mainly on the plain.',
    );
    // 45 s in two chunks: the same transcript as native and Transformers.
    final obama = await nano.doInference(
      await _bytes('data/obama_first_45_secs_ac1_ar16000.pcm'),
      language: 'en',
      mode: CohereTranscribeMode.verbatim,
    );
    expect(obama, startsWith('This week, I traveled to Chicago'));
    expect(obama, contains('and kept me going. Every day I learned from you.'));
    expect(obama, endsWith('the resilience, and the hope of the American.'));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('SenseVoice', () async {
    final senseVoice = SenseVoice.load(
      SenseVoiceBundle.inDirectory('web_models/senseVoice'),
    );
    expect(
      await senseVoice.doInference(
        await _bytes('data/audio_sample_ac1_ar16000.pcm'),
      ),
      'The rain in Spain falls mainly on the plain.',
    );
  });

  test('Wolf Defender', () async {
    final defender = WolfDefender.load(
      WolfDefenderBundle.inDirectory('web_models/wolfDefender'),
    );
    final golden =
        (jsonDecode(
                  utf8.decode(
                    await _bytes('data/wolf_defender/probability_golden.json'),
                  ),
                )
                as List)
            .cast<Map<String, dynamic>>();
    for (final entry in golden) {
      // The references use the window size of Patronus's inference.py.
      final result = await defender.classify(
        entry['text'] as String,
        windowSize: wolfDefenderMaxWindowSize,
      );
      expect(result.tokens, entry['tokens']);
      final expected = (entry['int8_weights'] as num).toDouble();
      // The references are from Apple M4; WebAssembly rounds differently.
      expect(result.injectionProbability, closeTo(expected, 0.1));
      expect(result.isInjection, expected > 0.5);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('DART-Prompt', () async {
    final detector = DartPrompt.load(
      DartPrompt.bundleInDirectory('web_models/dartPrompt'),
    );
    final golden =
        (jsonDecode(utf8.decode(await _bytes('data/dart_prompt/golden.json')))
                as List)
            .cast<Map<String, dynamic>>();
    for (final entry in golden.where((e) => e['probability'] != null)) {
      final reason = jsonEncode(entry['text']);
      final result = await detector.classify(entry['text'] as String);
      expect(result.tokens, (entry['ids'] as List).length, reason: reason);
      final expected = (entry['probability'] as num).toDouble();
      // The references are from Apple M4. WebAssembly differs by up to 0.111.
      expect(
        result.injectionProbability,
        closeTo(expected, 0.15),
        reason: reason,
      );
      if ((expected - 0.5).abs() > 0.15) {
        expect(result.isInjection, expected > 0.5, reason: reason);
      }
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('Silero VAD', () async {
    final golden =
        jsonDecode(
              utf8.decode(
                await _bytes('data/goldens/silero_vad_rain_in_spain.json'),
              ),
            )
            as Map<String, dynamic>;
    final input = (golden['input'] as String).replaceFirst('test/', '');
    final expected = (golden['output'] as List).cast<num>();
    final result = await SileroVad.load(
      'web_models/sileroVad/silero_vad_v6.2.1.onnx',
    ).doInference(await _bytes(input));
    final output = result['output'] as Float32List;
    expect(output, hasLength(expected.length));
    for (var i = 0; i < expected.length; i++) {
      expect(output[i], closeTo(expected[i], 1e-4), reason: 'frame $i');
    }
  });

  test('Pyannote', () async {
    final segments =
        await Pyannote.load('web_models/pyannote/pyannote_seg3.onnx').process(
          Pyannote.int16PcmBytesToFloat32(
            await _bytes('data/audio_sample_ac1_ar16000.pcm'),
          ),
        );
    expect(segments, isNotEmpty);
    for (final segment in segments) {
      expect(
        segment['stop'] as double,
        greaterThan(segment['start'] as double),
      );
    }
  });

  test('MiniLM L6 V2 and MSMARCO MiniLM L6 V3', () async {
    final tokens = MiniLmL6V2.tokenizer.tokenize('Hello').first.tokens;
    final miniLm = await MiniLmL6V2.load(
      'web_models/miniLmL6V2/miniLmL6V2.onnx',
    ).getEmbeddingAsVector(tokens);
    expect(miniLm, hasLength(384));
    expect(miniLm.every((v) => v.isFinite), isTrue);
    final msmarco = await MsmarcoMiniLmL6V3.load(
      'web_models/msmarcoMiniLmL6V3/msmarcoMiniLmL6V3.onnx',
    ).getEmbeddingAsVector(tokens);
    expect(msmarco, hasLength(384));
  });

  test('MinishLab potion8m', () async {
    final embedding = await MinishLab.load('web_models/minishLab/potion8m.onnx')
        .getEmbeddingAsVector(
          MinishLab.potion8mTokenizer.tokenize('Hello').first.tokens,
        );
    expect(embedding, hasLength(256));
    expect(embedding.norm(), closeTo(1, 1e-5));
  });

  test('Keyword spotter', () async {
    final spotter = await KeywordSpotter.load(
      bundle: KeywordSpotterBundle.gigaSpeech3m('web_models/keywordSpotter'),
      keywords: const [KeywordPhrase('rain in Spain')],
    );
    final detections = <KeywordDetection>[];
    final subscription = spotter.detections.listen(detections.add);
    try {
      final pcm = await _bytes('data/audio_sample_ac1_ar16000.pcm');
      const chunk = 3200;
      for (var offset = 0; offset < pcm.length; offset += chunk) {
        final end = offset + chunk < pcm.length ? offset + chunk : pcm.length;
        await spotter.acceptPcm16(pcm.sublist(offset, end));
      }
      await spotter.finish();
      expect(detections.map((d) => d.phrase), ['rain in Spain']);
    } finally {
      await subscription.cancel();
      await spotter.close();
    }
  });

  test('FUTO Swipe', () async {
    final swipe = await FutoSwipe.load(
      bundle: FutoSwipeBundle.fromDirectory('web_models/futoSwipe'),
    );
    try {
      expect(swipe.lexiconSize, greaterThan(1000));
      final predicted = await swipe.predictNextWords(const [
        'I',
        'went',
        'to',
        'the',
      ], count: 5);
      expect(predicted, hasLength(5));
    } finally {
      await swipe.close();
    }
  });

  // ADR 002 D7, I3. The Worker reports the files that it loaded.
  test('a model Worker loads ORT and its Wasm with the query', () async {
    final worker = _Worker(
      fonnxWebModuleUrl('magika_worker.js').toString().toJS,
      _WorkerOptions(type: 'module'),
    );
    try {
      final model = (await _bytes('web_models/magika/magika.onnx')).buffer.toJS;
      await _request(worker, 'loadModel', {'modelArrayBuffer': model});
      final urls = [
        for (final url
            in ((await _request(worker, 'resourceUrls', {}))['urls']!
                    as JSArray<JSString>)
                .toDart)
          Uri.parse(url.toDart),
      ];
      final loaded = urls.where((u) => u.path.contains('/packages/fonnx/web/'));
      _expectLoaded(loaded, {
        'ort.min.mjs',
        'ort-wasm-simd-threaded.mjs',
        'ort-wasm-simd-threaded.wasm',
      });
      for (final url in loaded) {
        expect(url.queryParameters['v'], webRuntimeVersion, reason: '$url');
      }
    } finally {
      worker.terminate();
    }
  });

  // The Kokoro Worker also loads its compiled Dart engine. The model test is
  // test/models/kokoro_web_test.dart: the Kokoro bundle is built locally.
  test('the Kokoro Worker loads ORT and its engine with the query', () async {
    final worker = _Worker(
      fonnxWebModuleUrl('kokoro_worker.js').toString().toJS,
      _WorkerOptions(type: 'module'),
    );
    try {
      final urls = [
        for (final url
            in ((await _request(worker, 'resourceUrls', {}))['urls']!
                    as JSArray<JSString>)
                .toDart)
          Uri.parse(url.toDart),
      ];
      final loaded = urls.where((u) => u.path.contains('/packages/fonnx/web/'));
      _expectLoaded(loaded, {'ort.min.mjs', 'kokoro_engine.dart.js'});
      for (final url in loaded) {
        expect(url.queryParameters['v'], webRuntimeVersion, reason: '$url');
      }
    } finally {
      worker.terminate();
    }
  });
}

Future<Uint8List> _bytes(String path) async {
  final response = await _fetch(path.toJS).toDart;
  if (!response.ok) fail('GET $path: HTTP ${response.status}');
  return (await response.arrayBuffer().toDart).toDart.asUint8List();
}

var _nextId = 0;

Future<Map<String, JSAny?>> _request(
  _Worker worker,
  String action,
  Map<String, JSAny?> payload,
) {
  final id = 'test-${_nextId++}';
  final completer = Completer<Map<String, JSAny?>>();
  worker.onmessage = ((_MessageEvent event) {
    final data = event.data.dartify()! as Map;
    if (data['messageId'] != id || completer.isCompleted) return;
    if (data['action'] == 'error') {
      completer.completeError(StateError('${data['error']}'));
    } else {
      completer.complete({
        for (final key in data.keys)
          '$key': (event.data! as JSObject).getProperty('$key'.toJS),
      });
    }
  }).toJS;
  final message = JSObject()
    ..setProperty('protocolVersion'.toJS, 1.toJS)
    ..setProperty('action'.toJS, action.toJS)
    ..setProperty('messageId'.toJS, id.toJS);
  for (final MapEntry(:key, :value) in payload.entries) {
    message.setProperty(key.toJS, value);
  }
  worker.postMessage(message);
  return completer.future.timeout(const Duration(minutes: 2));
}

@JS('fetch')
external JSPromise<_Response> _fetch(JSString url);

extension type _Response._(JSObject _) implements JSObject {
  external bool get ok;
  external int get status;
  external JSPromise<JSArrayBuffer> arrayBuffer();
}

extension type _WorkerOptions._(JSObject _) implements JSObject {
  external factory _WorkerOptions({String type});
}

extension type _MessageEvent._(JSObject _) implements JSObject {
  external JSAny? get data;
}

@JS('Worker')
extension type _Worker._(JSObject _) implements JSObject {
  external factory _Worker(JSString url, _WorkerOptions options);
  external void postMessage(JSAny? message);
  external void terminate();
  external set onmessage(JSFunction? handler);
}

/// Safari lists no resource entry for an .mjs module a new worker imports
/// from its memory cache (an earlier test loaded it), so on Safari only the
/// other files are required. Chrome and Firefox must list every file.
void _expectLoaded(Iterable<Uri> loaded, Set<String> all) {
  final names = loaded.map((u) => u.pathSegments.last).toSet();
  if (_isSafari) {
    expect(names, containsAll(all.where((n) => !n.endsWith('.mjs'))));
    expect(names.difference(all), isEmpty);
  } else {
    expect(names, all);
  }
}

bool get _isSafari {
  final ua = _navigatorUserAgent.toDart;
  return ua.contains('Safari/') &&
      !ua.contains('Chrome/') &&
      !ua.contains('Firefox/');
}

@JS('navigator.userAgent')
external JSString get _navigatorUserAgent;
