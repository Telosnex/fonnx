/// Restores a Cohere Transcribe ONNX bundle from its Hugging Face layout:
/// `byte-shuffle-gzip-v1` weights become `.onnx.data` files, and every file
/// is checked against the SHA-256 in `manifest.json`.
///
/// ```sh
/// dart run tool/cohere_transcribe/unpack.dart \
///   --source <download> --output example/assets/models/cohereTranscribe/nano
/// ```
///
/// The format is in the bundle's FORMAT.md. This replaces its `unpack.py`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

const _kBlockBytes = 1024 * 1024;

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption('source', mandatory: true, help: 'The downloaded bundle.')
    ..addOption('output', mandatory: true, help: 'A new or empty directory.');
  final ArgResults args;
  try {
    args = parser.parse(arguments);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n${parser.usage}');
    exit(64);
  }
  final source = Directory(args.option('source')!);
  final output = Directory(args.option('output')!);
  if (output.existsSync() && output.listSync().isNotEmpty) {
    stderr.writeln('${output.path} is not empty');
    exit(73);
  }
  final manifestFile = File(p.join(source.path, 'manifest.json'));
  final manifest =
      jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
  if (manifest['schema_version'] != 1 ||
      manifest['storage_block_bytes'] != _kBlockBytes) {
    stderr.writeln('Unsupported manifest');
    exit(65);
  }
  final files = manifest['files'] as Map<String, dynamic>;
  for (final MapEntry(:key, :value) in files.entries) {
    final entry = value as Map<String, dynamic>;
    final asset = entry['asset'] as String;
    _checkRelative(key);
    _checkRelative(asset);
    final from = File(p.join(source.path, asset));
    final to = File(p.join(output.path, key));
    await to.parent.create(recursive: true);
    final digest = switch (entry['encoding']) {
      'raw' => await _copy(from, to),
      'byte-shuffle-gzip-v1' => await _unshuffle(
        from,
        to,
        entry['bytes'] as int,
      ),
      final other => throw FormatException('Unsupported encoding $other'),
    };
    final length = await to.length();
    if (length != entry['bytes'] || digest != entry['sha256']) {
      await to.delete();
      stderr.writeln('Checksum mismatch: $key');
      exit(65);
    }
    entry
      ..['asset'] = key
      ..['encoding'] = 'raw'
      ..['asset_bytes'] = entry['bytes']
      ..['asset_sha256'] = entry['sha256'];
    stdout.writeln('Verified $key');
  }
  for (final name in const ['tokenizer.json', 'model_io.json']) {
    final from = File(p.join(source.path, name));
    if (from.existsSync()) await from.copy(p.join(output.path, name));
  }
  await File(
    p.join(output.path, 'manifest.json'),
  ).writeAsString('${const JsonEncoder.withIndent('  ').convert(manifest)}\n');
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
