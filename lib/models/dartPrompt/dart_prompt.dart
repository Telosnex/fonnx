import '../wolfDefender/src/wolf_defender_engine.dart';
import '../wolfDefender/wolf_defender.dart';
import '../wolfDefender/wolf_defender_none.dart'
    if (dart.library.io) '../wolfDefender/wolf_defender_native.dart'
    if (dart.library.js_interop) '../wolfDefender/wolf_defender_web.dart';

/// DART-Prompt-308M with its published int8 weights in `MatMulNBits`, the
/// operation that the Wolf Defender file uses. The published file uses
/// `MatMulInteger`, and its decisions change between CPUs and on WebAssembly.
/// `tool/dart_prompt/convert_model.py` writes this file.
const dartPromptModelFileName = 'dart_prompt_308m_int8_weights.onnx';

const dartPromptTokenizerFileName = 'dart_prompt_308m_tokenizer.bin';

/// Detects prompt injections with DART-Prompt-308M (MIT), by
/// Harvard-LocalLegends. Compared with [WolfDefender], it finds more of the
/// attacks in tool results, flags more clean tool results, and is larger and
/// slower.
///
/// It has the same interface and results as [WolfDefender]. The probability
/// of a long text is the highest probability of its windows.
abstract final class DartPrompt {
  static WolfDefender? _instance;

  /// [dartPromptModelFileName] and [dartPromptTokenizerFileName] in
  /// [directory]. On web, [directory] is a URL.
  static WolfDefenderBundle bundleInDirectory(String directory) {
    final base = '$directory${directory.endsWith('/') ? '' : '/'}';
    return WolfDefenderBundle(
      modelPath: '$base$dartPromptModelFileName',
      tokenizerPath: '$base$dartPromptTokenizerFileName',
    );
  }

  /// Returns the one instance, which is separate from that of
  /// [WolfDefender.load]. It loads the model on first use.
  static WolfDefender load(WolfDefenderBundle bundle) {
    if (bundle.modelPath.trim().isEmpty ||
        bundle.tokenizerPath.trim().isEmpty) {
      throw ArgumentError.value(bundle, 'bundle', 'Paths must not be empty');
    }
    final current = _instance;
    if (current != null && current.bundle != bundle) {
      throw StateError('DartPrompt is already loaded from ${current.bundle}');
    }
    return _instance ??= getWolfDefender(
      bundle,
      pooling: WolfDefenderPooling.maximum,
    );
  }
}
