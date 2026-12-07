import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:fonnx/onnx/ort_ffi_bindings.dart' hide calloc, free, malloc;
import 'package:fonnx/src/ort_session_graph.dart';
import 'package:path/path.dart' as p;

import '../cohere_transcribe.dart';
import 'cohere_transcribe_engine.dart';

const _kSelfPrefix = 'cache.self_attention_cache.';
const _kCrossPrefix = 'cache.cross_attention_cache.';

/// The graphs and their weights, in the order encoder, cache_init, decoder.
const _kGraphFiles = [
  _GraphFile(CohereTranscribeFile.encoder, CohereTranscribeFile.encoderData),
  _GraphFile(
    CohereTranscribeFile.cacheInit,
    CohereTranscribeFile.cacheInitData,
  ),
  _GraphFile(CohereTranscribeFile.decoder, CohereTranscribeFile.decoderData),
];

final class _GraphFile {
  const _GraphFile(this.graph, this.data);

  final CohereTranscribeFile graph;
  final CohereTranscribeFile data;
}

/// Runs the encoder, cache initializer and decoder of a Cohere Transcribe
/// bundle with ORT through FFI. Each `.onnx.data` file must sit beside its
/// graph; ORT finds it from the graph's path.
final class NativeCohereTranscribeOnnxBackend
    implements CohereTranscribeOnnxBackend {
  NativeCohereTranscribeOnnxBackend._(
    this._encoder,
    this._cacheInit,
    this._decoder,
    this._io,
  );

  /// Opens the graphs of [bundle]. Each graph's weights must be next to it,
  /// with the name that the graph gives them. `model_io.json` gives the
  /// cache names and shapes.
  factory NativeCohereTranscribeOnnxBackend.open(
    CohereTranscribeBundle bundle,
  ) {
    for (final file in _kGraphFiles) {
      final expected = p.join(
        p.dirname(bundle[file.graph]),
        file.data.fileName(bundle.model),
      );
      if (p.normalize(bundle[file.data]) != p.normalize(expected)) {
        throw ArgumentError(
          'The weights of ${file.graph.name} must be at $expected, '
          'not ${bundle[file.data]}',
        );
      }
    }
    final io = _ModelIo.parse(
      File(bundle[CohereTranscribeFile.modelIo]).readAsStringSync(),
    );
    final graphs = <OrtSessionGraph>[];
    try {
      for (final file in _kGraphFiles) {
        graphs.add(OrtSessionGraph(bundle[file.graph]));
      }
    } catch (_) {
      for (final graph in graphs) {
        graph.close();
      }
      rethrow;
    }
    return NativeCohereTranscribeOnnxBackend._(
      graphs[0],
      graphs[1],
      graphs[2],
      io,
    );
  }

  final OrtSessionGraph _encoder;
  final OrtSessionGraph _cacheInit;
  final OrtSessionGraph _decoder;
  final _ModelIo _io;

  OwnedOrtValue? _encoderMask;

  /// By cache name without the `input.`/`output.` prefix.
  final _cross = <String, OwnedOrtValue>{};
  final _self = <String, OwnedOrtValue>{};
  var _closed = false;

  @override
  Future<void> encode(Float32List features, int frames, int validFrames) async {
    _ensureOpen();
    _releaseState();
    final bins = features.length ~/ frames;
    final input = _encoder.floatTensor(features, [1, frames, bins]);
    final mask = _encoder.boolTensor(
      List<bool>.generate(frames, (t) => t < validFrames),
      [1, frames],
    );
    List<Pointer<OrtValue>> encoded = const [];
    List<Pointer<OrtValue>> caches = const [];
    try {
      encoded = _encoder.run(
        inputNames: const ['input_features', 'input.attention_mask'],
        inputValues: [input.value, mask.value],
        outputNames: const ['last_hidden_state', 'output.attention_mask'],
      );
      caches = _cacheInit.run(
        inputNames: const [
          'encoder_outputs.last_hidden_state',
          'encoder_outputs.attention_mask',
        ],
        inputValues: encoded,
        outputNames: _io.cacheInitOutputs,
      );
      for (var i = 0; i < caches.length; i++) {
        _cross[_bare(_io.cacheInitOutputs[i])] = OwnedOrtValue(
          _cacheInit,
          caches[i],
        );
      }
      caches = const [];
      // The decoder reads the encoder mask; the hidden state is released.
      _encoderMask = OwnedOrtValue(_encoder, encoded[1]);
      _encoder.releaseValue(encoded[0]);
      encoded = const [];
      for (final input in _io.decoderSelfInputs) {
        _self[_bare(input.name)] = _decoder.zeroFloatTensor(input.emptyShape);
      }
    } finally {
      input.release();
      mask.release();
      for (final value in [...encoded, ...caches]) {
        _encoder.releaseValue(value);
      }
    }
  }

  @override
  Future<Float32List> decode(int token) async {
    _ensureOpen();
    final mask = _encoderMask;
    if (mask == null) throw StateError('Call encode first');
    final ids = _decoder.int64Tensor(Int64List.fromList([token]), const [1, 1]);
    final names = <String>[
      'decoder_input_ids',
      'encoder_outputs.attention_mask',
    ];
    final values = <Pointer<OrtValue>>[ids.value, mask.value];
    for (final name in _io.decoderCacheInputs) {
      final bare = _bare(name);
      final value = _self[bare] ?? _cross[bare];
      if (value == null) throw StateError('No value for decoder input $name');
      names.add(name);
      values.add(value.value);
    }
    List<Pointer<OrtValue>> outputs = const [];
    try {
      outputs = _decoder.run(
        inputNames: names,
        inputValues: values,
        outputNames: _io.decoderOutputs,
      );
      final logits = _decoder.copyFloatTensor(outputs[0]);
      _decoder.releaseValue(outputs[0]);
      for (var i = 1; i < outputs.length; i++) {
        final bare = _bare(_io.decoderOutputs[i]);
        _self[bare]?.release();
        _self[bare] = OwnedOrtValue(_decoder, outputs[i]);
      }
      outputs = const [];
      return logits;
    } finally {
      ids.release();
      for (final output in outputs) {
        _decoder.releaseValue(output);
      }
    }
  }

  void _releaseState() {
    _encoderMask?.release();
    _encoderMask = null;
    for (final value in [..._cross.values, ..._self.values]) {
      value.release();
    }
    _cross.clear();
    _self.clear();
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _releaseState();
    _encoder.close();
    _cacheInit.close();
    _decoder.close();
  }

  void _ensureOpen() {
    if (_closed) throw StateError('Cohere Transcribe backend is closed');
  }
}

/// A cache name without its leading `input.` or `output.`.
String _bare(String name) {
  for (final prefix in const ['input.', 'output.']) {
    if (name.startsWith(prefix)) return name.substring(prefix.length);
  }
  return name;
}

/// The graph interfaces in `model_io.json` that the backend needs.
final class _ModelIo {
  _ModelIo({
    required this.cacheInitOutputs,
    required this.decoderCacheInputs,
    required this.decoderSelfInputs,
    required this.decoderOutputs,
  });

  factory _ModelIo.parse(String json) {
    final io = jsonDecode(json) as Map<String, dynamic>;
    List<Map<String, dynamic>> tensors(String graph, String kind) =>
        ((io[graph] as Map<String, dynamic>)[kind] as List)
            .cast<Map<String, dynamic>>();

    final cacheInitOutputs = [
      for (final t in tensors('cache_init', 'outputs')) t['name'] as String,
    ];
    final decoderCacheInputs = <String>[];
    final decoderSelfInputs = <_SelfCacheInput>[];
    for (final t in tensors('decoder', 'inputs')) {
      final name = t['name'] as String;
      final bare = _bare(name);
      if (!bare.startsWith('cache.')) continue;
      decoderCacheInputs.add(name);
      if (bare.startsWith(_kSelfPrefix)) {
        // [1, heads, length, head_dim]; the length starts at 0.
        final shape = (t['shape'] as List)
            .map((d) => d is int ? d : int.tryParse('$d') ?? 0)
            .toList();
        shape[2] = 0;
        decoderSelfInputs.add(_SelfCacheInput(name, shape));
      } else if (!bare.startsWith(_kCrossPrefix)) {
        throw FormatException('Unknown decoder cache input $name');
      }
    }
    final decoderOutputs = [
      for (final t in tensors('decoder', 'outputs')) t['name'] as String,
    ];
    if (decoderOutputs.first != 'logits') {
      throw const FormatException('The first decoder output must be logits');
    }
    return _ModelIo(
      cacheInitOutputs: cacheInitOutputs,
      decoderCacheInputs: decoderCacheInputs,
      decoderSelfInputs: decoderSelfInputs,
      decoderOutputs: decoderOutputs,
    );
  }

  final List<String> cacheInitOutputs;
  final List<String> decoderCacheInputs;
  final List<_SelfCacheInput> decoderSelfInputs;
  final List<String> decoderOutputs;
}

final class _SelfCacheInput {
  _SelfCacheInput(this.name, this.emptyShape);

  final String name;
  final List<int> emptyShape;
}
