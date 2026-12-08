/// Makes the fonnx files of a Cohere Transcribe ONNX bundle from its
/// Hugging Face download (whisperian's `cohere-transcribe-2.0*-onnx`
/// repositories):
///
/// - `byte-shuffle-gzip-v1` weights are restored, and every file is checked
///   against the SHA-256 in the download's bundle manifest: `manifest.json`,
///   or the `onnx_bundle` section of `config.json`.
/// - If the download has no `model_io.json`, the tool writes it from the
///   graphs.
/// - The files get flat names that start with `--prefix`, as the
///   `telosnex/fonnx` repository on Hugging Face needs (ADR 001 D4). Each
///   graph's weights file is `<graph file>.data`. The graphs name their
///   weights file, so the tool changes that name in each graph. The weights
///   are unchanged.
///
/// ```sh
/// dart run tool/cohere_transcribe/unpack.dart \
///   --source <download> --prefix cohere_transcribe_2_nano \
///   --output example/assets/models/cohereTranscribe
/// ```
///
/// This replaces the download's `unpack.py`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'onnx_external_data.dart';
import 'onnx_model_io.dart';

const _kBlockBytes = 1024 * 1024;
const _kGraphs = ['encoder', 'cache_init', 'decoder'];

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption('source', mandatory: true, help: 'The downloaded bundle.')
    ..addOption(
      'prefix',
      mandatory: true,
      help: 'The start of each file name, e.g. cohere_transcribe_2_nano.',
    )
    ..addOption('output', mandatory: true, help: 'The output directory.');
  final ArgResults args;
  try {
    args = parser.parse(arguments);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n${parser.usage}');
    exit(64);
  }
  final source = Directory(args.option('source')!);
  final output = Directory(args.option('output')!);
  final prefix = args.option('prefix')!;
  if (!RegExp(r'^[a-z0-9_]+$').hasMatch(prefix)) {
    stderr.writeln('--prefix: use a-z, 0-9 and _');
    exit(64);
  }
  final manifestFile = File(p.join(source.path, 'manifest.json'));
  final manifest = manifestFile.existsSync()
      ? jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>
      : (jsonDecode(
                  await File(p.join(source.path, 'config.json')).readAsString(),
                )
                as Map<String, dynamic>)['onnx_bundle']
            as Map<String, dynamic>;
  if (manifest['schema_version'] != 1 ||
      manifest['storage_block_bytes'] != _kBlockBytes) {
    stderr.writeln('Unsupported manifest');
    exit(65);
  }

  // The fonnx name of each file of the download.
  final names = <String, String>{
    for (final graph in _kGraphs) ...{
      '$graph/model.onnx': '${prefix}_$graph.onnx',
      '$graph/model.onnx.data': '${prefix}_$graph.onnx.data',
    },
    'frontend.f32': '${prefix}_frontend.f32',
    'tokenizer.json': '${prefix}_tokenizer.json',
    'model_io.json': '${prefix}_model_io.json',
  };
  await output.create(recursive: true);
  final staging = await output.createTemp('.unpack_');
  try {
    final files = manifest['files'] as Map<String, dynamic>;
    for (final MapEntry(:key, :value) in files.entries) {
      final entry = value as Map<String, dynamic>;
      final name = names[key];
      if (name == null) throw FormatException('Unknown bundle file $key');
      final asset = entry['asset'] as String;
      _checkRelative(asset);
      final from = File(p.join(source.path, asset));
      if (entry['asset_sha256'] case final String packed) {
        final digest = await sha256.bind(from.openRead()).first;
        if (await from.length() != entry['asset_bytes'] ||
            '$digest' != packed) {
          throw FormatException('Download checksum mismatch: $asset');
        }
      }
      final to = File(p.join(staging.path, name));
      final digest = switch (entry['encoding']) {
        'raw' => await _copy(from, to),
        'byte-shuffle-gzip-v1' => await _unshuffle(
          from,
          to,
          entry['bytes'] as int,
        ),
        final other => throw FormatException('Unsupported encoding $other'),
      };
      if (await to.length() != entry['bytes'] || digest != entry['sha256']) {
        throw FormatException('Checksum mismatch: $key');
      }
      stdout.writeln('Verified $key');
    }
    if (!files.containsKey('tokenizer.json')) {
      await File(
        p.join(source.path, 'tokenizer.json'),
      ).copy(p.join(staging.path, names['tokenizer.json']!));
    }
    final modelIo = File(p.join(source.path, 'model_io.json'));
    final modelIoTarget = p.join(staging.path, names['model_io.json']!);
    if (files.containsKey('model_io.json')) {
      // Restored above.
    } else if (modelIo.existsSync()) {
      await modelIo.copy(modelIoTarget);
    } else {
      final io = {
        for (final graph in _kGraphs)
          graph: onnxModelIo(
            await File(
              p.join(staging.path, '${prefix}_$graph.onnx'),
            ).readAsBytes(),
          ),
      };
      await File(
        modelIoTarget,
      ).writeAsString('${const JsonEncoder.withIndent('  ').convert(io)}\n');
      stdout.writeln('Wrote model_io.json from the graphs');
    }

    for (final graph in _kGraphs) {
      final file = File(p.join(staging.path, '${prefix}_$graph.onnx'));
      final rewritten = renameExternalData(
        await file.readAsBytes(),
        from: 'model.onnx.data',
        to: '${prefix}_$graph.onnx.data',
      );
      await file.writeAsBytes(rewritten.bytes);
      stdout.writeln(
        'Renamed the weights file of $graph in ${rewritten.tensors} tensors',
      );
    }

    // The manifest without the Hugging Face storage of the files.
    manifest
      ..remove('files')
      ..remove('storage_block_bytes');
    await File(p.join(staging.path, '${prefix}_manifest.json')).writeAsString(
      '${const JsonEncoder.withIndent('  ').convert(manifest)}\n',
    );

    for (final entity in staging.listSync()) {
      final target = p.join(output.path, p.basename(entity.path));
      if (File(target).existsSync()) File(target).deleteSync();
      entity.renameSync(target);
    }
  } finally {
    await staging.delete(recursive: true);
  }
  for (final entity
      in output.listSync()..sort((a, b) => a.path.compareTo(b.path))) {
    if (entity is File && p.basename(entity.path).startsWith(prefix)) {
      final digest = await sha256.bind(entity.openRead()).first;
      stdout.writeln(
        '${p.basename(entity.path)} ${entity.lengthSync()} $digest',
      );
    }
  }
}

void _checkRelative(String path) {
  if (p.isAbsolute(path) || p.split(path).contains('..')) {
    throw FormatException('Unsafe bundle path: $path');
  }
}

Future<String> _copy(File from, File to) async {
  final sink = _HashingSink(to);
  await from.openRead().forEach(sink.add);
  return sink.close();
}

/// gunzips [from], then undoes the byte shuffle of each 1 MiB block.
Future<String> _unshuffle(File from, File to, int bytes) async {
  final sink = _HashingSink(to);
  final block = Uint8List(_kBlockBytes);
  var filled = 0;
  var remaining = bytes;
  int blockLength() => remaining < _kBlockBytes ? remaining : _kBlockBytes;

  void flush() {
    final n = filled;
    final plane = n ~/ 4;
    final restored = Uint8List(n);
    for (var i = 0; i < plane; i++) {
      restored[4 * i] = block[i];
      restored[4 * i + 1] = block[plane + i];
      restored[4 * i + 2] = block[2 * plane + i];
      restored[4 * i + 3] = block[3 * plane + i];
    }
    for (var i = plane * 4; i < n; i++) {
      restored[i] = block[i];
    }
    sink.add(restored);
    remaining -= n;
    filled = 0;
  }

  await for (final chunk in from.openRead().transform(gzip.decoder)) {
    var offset = 0;
    while (offset < chunk.length) {
      if (remaining == 0) throw FormatException('Oversized: ${from.path}');
      final want = blockLength() - filled;
      final take = want < chunk.length - offset ? want : chunk.length - offset;
      block.setRange(filled, filled + take, chunk, offset);
      filled += take;
      offset += take;
      if (filled == blockLength()) flush();
    }
  }
  if (remaining != 0) throw FormatException('Truncated: ${from.path}');
  return sink.close();
}

final class _HashingSink {
  _HashingSink(File file) : _file = file.openWrite() {
    _hash = sha256.startChunkedConversion(_digest);
  }

  final IOSink _file;
  final _digest = _DigestSink();
  late final ByteConversionSink _hash;

  void add(List<int> bytes) {
    _file.add(bytes);
    _hash.add(bytes);
  }

  Future<String> close() async {
    _hash.close();
    await _file.close();
    return _digest.value.toString();
  }
}

final class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
