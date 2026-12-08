import 'dart:js_interop';
import 'dart:typed_data';

import 'package:fonnx/extensions/uint8list.dart';
import 'package:fonnx/src/web_loader.dart';

import 'cohere_transcribe.dart';
import 'src/cohere_transcribe_engine.dart';

CohereTranscribe getCohereTranscribe(CohereTranscribeBundle bundle) {
  if (!bundle.model.runsOnWeb) {
    throw UnsupportedError(
      'Cohere Transcribe ${bundle.model.name} does not run on web',
    );
  }
  return CohereTranscribeWeb(bundle);
}

@JS('window.fonnxCohereTranscribeLoad')
external JSPromise<JSAny?> _loadJs(JSString engineId, _LoadRequest request);

extension type _LoadRequest._(JSObject _) implements JSObject {
  external factory _LoadRequest({
    JSString modelIoUrl,
    JSArray<_GraphRequest> graphs,
  });
}

/// A graph's URL, its weights' URL, and the name that the graph gives its
/// weights.
extension type _GraphRequest._(JSObject _) implements JSObject {
  external factory _GraphRequest({
    JSString name,
    JSString modelUrl,
    JSString dataUrl,
    JSString dataPath,
  });
}

@JS('window.fonnxCohereTranscribeEncode')
external JSPromise<JSAny?> _encodeJs(
  JSString engineId,
  JSFloat32Array features,
  JSNumber frames,
  JSNumber validFrames,
);

@JS('window.fonnxCohereTranscribeDecode')
external JSPromise<JSFloat32Array> _decodeJs(JSString engineId, JSNumber token);

@JS('window.fonnxCohereTranscribeClose')
external JSPromise<JSAny?> _closeJs(JSString engineId);

@JS('fetch')
external JSPromise<_Response> _fetch(JSString url);

extension type _Response._(JSObject _) implements JSObject {
  external bool get ok;
  external int get status;
  external JSPromise<JSString> text();
  external JSPromise<JSArrayBuffer> arrayBuffer();
}

/// Cohere Transcribe on web. The ORT sessions and the attention caches live
/// in a Web Worker. The features and the decoding run here, in the same Dart
/// code as native.
class CohereTranscribeWeb implements CohereTranscribe {
  CohereTranscribeWeb(this.bundle);

  @override
  final CohereTranscribeBundle bundle;

  final _backend = WebCohereTranscribeOnnxBackend();
  Future<CohereTranscribeEngine>? _engine;
  Future<void> _pending = Future<void>.value();

  @override
  Future<String> doInference(
    Uint8List bytes, {
    String language = 'auto',
    CohereTranscribeMode mode = CohereTranscribeMode.clean,
  }) {
    final samples = bytes.toAudioFloat32List();
    return _enqueue(() async {
      final engine = await (_engine ??= _load().catchError((Object error) {
        _engine = null;
        throw error;
      }));
      return engine.transcribe(samples, language: language, mode: mode.name);
    });
  }

  Future<CohereTranscribeEngine> _load() async {
    final [manifest, tokenizer] = await Future.wait([
      _text(bundle[CohereTranscribeFile.manifest]),
      _text(bundle[CohereTranscribeFile.tokenizer]),
    ]);
    final frontend = await _bytes(bundle[CohereTranscribeFile.frontend]);
    final engine = CohereTranscribeEngine.parse(
      _backend,
      manifestJson: manifest,
      tokenizerJson: tokenizer,
      frontendBytes: frontend,
    );
    await _backend.load(bundle);
    return engine;
  }

  @override
  Future<void> close() => _enqueue(() async {
    final engine = _engine;
    _engine = null;
    if (engine != null) await (await engine).close();
  });

  /// Runs one transcription at a time; each one uses the decoder caches.
  Future<T> _enqueue<T>(Future<T> Function() operation) {
    final result = _pending.then((_) => operation());
    _pending = result.then<void>((_) {}, onError: (_, _) {});
    return result;
  }
}

Future<_Response> _get(String url) async {
  final response = await _fetch(url.toJS).toDart;
  if (!response.ok) {
    throw StateError('Cohere Transcribe $url: HTTP ${response.status}');
  }
  return response;
}

Future<String> _text(String url) async =>
    (await (await _get(url)).text().toDart).toDart;

Future<Uint8List> _bytes(String url) async =>
    (await (await _get(url)).arrayBuffer().toDart).toDart.asUint8List();

final class WebCohereTranscribeOnnxBackend
    implements CohereTranscribeOnnxBackend {
  WebCohereTranscribeOnnxBackend()
    : _engineId =
          'fonnx-cohere-transcribe-'
          '${DateTime.now().microsecondsSinceEpoch}-${_nextId++}';

  static var _nextId = 0;
  final String _engineId;

  Future<void> load(CohereTranscribeBundle bundle) async {
    _GraphRequest graph(
      String name,
      CohereTranscribeFile model,
      CohereTranscribeFile data,
    ) => _GraphRequest(
      name: name.toJS,
      modelUrl: bundle[model].toJS,
      dataUrl: bundle[data].toJS,
      dataPath: data.fileName(bundle.model).toJS,
    );

    await loadFonnxWebModule('cohere_transcribe_init.js');
    await _loadJs(
      _engineId.toJS,
      _LoadRequest(
        modelIoUrl: bundle[CohereTranscribeFile.modelIo].toJS,
        graphs: [
          graph(
            'encoder',
            CohereTranscribeFile.encoder,
            CohereTranscribeFile.encoderData,
          ),
          graph(
            'cache_init',
            CohereTranscribeFile.cacheInit,
            CohereTranscribeFile.cacheInitData,
          ),
          graph(
            'decoder',
            CohereTranscribeFile.decoder,
            CohereTranscribeFile.decoderData,
          ),
        ].toJS,
      ),
    ).toDart;
  }

  @override
  Future<void> encode(Float32List features, int frames, int validFrames) =>
      _encodeJs(
        _engineId.toJS,
        features.toJS,
        frames.toJS,
        validFrames.toJS,
      ).toDart;

  @override
  Future<Float32List> decode(int token) async =>
      (await _decodeJs(_engineId.toJS, token.toJS).toDart).toDart;

  @override
  Future<void> close() async {
    await _closeJs(_engineId.toJS).toDart;
  }
}
