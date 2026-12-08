// Downloads the model files from Hugging Face into example/assets/models
// (ADR 001 D5). Each download is pinned to the Hugging Face commit of its
// entry in native_artifacts/manifest.json and checked by SHA-256. A file that
// is already there with that SHA-256 is kept.
//
// Usage: dart run tool/fetch_hf_models.dart [--exclude <prefix>]... [<path> ...]
//
// Each <path> is below example/assets/models: a file, or a directory such as
// `futoSwipe`. With no <path>, the tool downloads every model (5.7 GB; 2.2 GB without
// Cohere Transcribe large).
// `--exclude` skips each file whose path starts with <prefix>, for example
// `cohereTranscribe/cohere_transcribe_2_large`, as CI does.
import 'dart:io';

import 'package:kiln/runtime.dart';

import 'hf/models.dart';

Future<void> main(List<String> arguments) async {
  final root = File.fromUri(Platform.script).parent.parent;
  String normalize(String path) =>
      path.replaceAll(r'\', '/').replaceFirst(RegExp(r'/$'), '');
  final prefixes = <String>[];
  final excluded = <String>[];
  for (var i = 0; i < arguments.length; i++) {
    if (arguments[i] == '--exclude') {
      if (i + 1 == arguments.length) throw ArgumentError('--exclude <prefix>');
      excluded.add(normalize(arguments[++i]));
    } else {
      prefixes.add(normalize(arguments[i]));
    }
  }
  bool selected(HfModel model) =>
      !excluded.any(model.modelPath.startsWith) &&
      (prefixes.isEmpty ||
          prefixes.any(
            (prefix) =>
                model.modelPath == prefix ||
                model.modelPath.startsWith('$prefix/'),
          ));

  final models = hfModels(await readManifest(root)).where(selected).toList();
  if (models.isEmpty) throw ArgumentError('No model matches $arguments');
  for (final model in models) {
    if (model.commit == null) {
      throw StateError(
        '${model.path} is not on Hugging Face yet. '
        'Run dart run tool/publish_models.dart.',
      );
    }
    final file = model.file(root);
    final path = await ensureRuntimeFile(
      RuntimeFile(
        name: file.uri.pathSegments.last,
        sha256: model.sha256,
        bytes: model.bytes,
        url: model.url,
      ),
      file.parent,
    );
    stdout.writeln('OK: ${path.path}');
  }
}
