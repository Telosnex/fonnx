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

/// The Cohere Transcribe models that fonnx runs.
enum CohereTranscribeModel {
  /// Cohere Transcribe 2.0 nano (456M parameters), the ONNX export with
  /// 4-bit MatMul weights: 482 MB.
  nano('cohere_transcribe_2_nano'),

  /// Cohere Transcribe 2.0 (2B parameters), the ONNX export with 8-bit
  /// MatMul weights in the encoder and a float32 decoder: 3.46 GB. Native
  /// platforms only: see [runsOnWeb].
  large('cohere_transcribe_2_large', runsOnWeb: false);

  const CohereTranscribeModel(this.filePrefix, {this.runsOnWeb = true});

  /// The start of the name of each file of the model.
  final String filePrefix;

  /// Whether the model runs on web. The encoder weights of [large] are a
  /// 2.9 GB file, which Chrome does not fetch, and its weights are near the
  /// 4 GB memory limit of ORT web.
  final bool runsOnWeb;

  /// The names of the files of the model: the runtime file names of
  /// `package:fonnx/runtime_models.dart`.
  List<String> get fileNames => [
    for (final file in CohereTranscribeFile.values) file.fileName(this),
  ];
}

/// The files of a [CohereTranscribeModel].
enum CohereTranscribeFile {
  encoder('encoder.onnx'),
  encoderData('encoder.onnx.data'),
  cacheInit('cache_init.onnx'),
  cacheInitData('cache_init.onnx.data'),
  decoder('decoder.onnx'),
  decoderData('decoder.onnx.data'),

  /// The audio frontend, prompts and decoding limits.
  manifest('manifest.json'),

  /// The names and shapes of the graphs' inputs and outputs.
  modelIo('model_io.json'),
  tokenizer('tokenizer.json'),

  /// The Hann window and mel filters of the audio frontend.
  frontend('frontend.f32');

  const CohereTranscribeFile(this.suffix);

  final String suffix;

  String fileName(CohereTranscribeModel model) => '${model.filePrefix}_$suffix';
}

/// The files of a [CohereTranscribeModel], by [CohereTranscribeFile].
///
/// Each graph names its weights file: on native platforms the weights must
/// be next to the graph, with the name of [CohereTranscribeFile]. On web,
/// each file can have any URL.
final class CohereTranscribeBundle {
  CohereTranscribeBundle.files(
    this.model,
    Map<CohereTranscribeFile, String> paths,
  ) : paths = Map.unmodifiable(paths) {
    final missing = [
      for (final file in CohereTranscribeFile.values)
        if (paths[file]?.trim().isEmpty ?? true) file.name,
    ];
    if (missing.isNotEmpty) {
      throw ArgumentError.value(
        paths,
        'paths',
        'No path for ${missing.join(', ')}',
      );
    }
  }

  /// The files of [model] in [directory], with their runtime file names. On
  /// web, [directory] is a URL.
  factory CohereTranscribeBundle.inDirectory(
    CohereTranscribeModel model,
    String directory,
  ) {
    final base = '$directory${directory.endsWith('/') ? '' : '/'}';
    return CohereTranscribeBundle.files(model, {
      for (final file in CohereTranscribeFile.values)
        file: '$base${file.fileName(model)}',
    });
  }

  final CohereTranscribeModel model;
  final Map<CohereTranscribeFile, String> paths;

  String operator [](CohereTranscribeFile file) => paths[file]!;

  @override
  bool operator ==(Object other) =>
      other is CohereTranscribeBundle &&
      other.model == model &&
      CohereTranscribeFile.values.every((f) => other.paths[f] == paths[f]);

  @override
  int get hashCode => Object.hash(
    model,
    Object.hashAll([for (final f in CohereTranscribeFile.values) paths[f]]),
  );

  @override
  String toString() =>
      'CohereTranscribeBundle(${model.name}, ${this[CohereTranscribeFile.encoder]})';
}

/// Speech-to-text with Cohere Transcribe 2.0 on native platforms and web.
///
/// On web, ORT uses threads only on a cross-origin isolated page. Without
/// them nano decodes at about half of real time; with 4 threads, about 9
/// times real time.
abstract class CohereTranscribe {
  static final _instances = <CohereTranscribeModel, CohereTranscribe>{};

  CohereTranscribeBundle get bundle;

  /// Returns the one instance for the model of [bundle]. It loads the model
  /// on first use. Each [CohereTranscribeModel] can be loaded once, from one
  /// bundle.
  ///
  /// On web, throws [UnsupportedError] for a model that does not
  /// [CohereTranscribeModel.runsOnWeb].
  static CohereTranscribe load(CohereTranscribeBundle bundle) {
    final current = _instances[bundle.model];
    if (current != null && current.bundle != bundle) {
      throw StateError(
        'CohereTranscribe is already loaded from ${current.bundle}',
      );
    }
    return _instances[bundle.model] ??= getCohereTranscribe(bundle);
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
