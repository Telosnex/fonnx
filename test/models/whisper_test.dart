import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:fonnx/models/whisper/whisper.dart';
import 'package:fonnx/models/whisper/whisper_native.dart';

void main() {
  /// This is the smallest model I'm comfortable checking into Git, but
  /// whisper_small is the model I'd use in production: word error rate is
  /// too high for whisper_tiny and whisper_base. The size advantage isn't
  /// worth the accuracy loss, it's too frustrating to use.
  final whisper = WhisperNative(
    WhisperBundle.tiny('example/assets/models/whisper'),
  );

  test('Whisper works', () async {
    final bytes = await File(
      'test/data/audio_sample_ac1_ar16000.pcm',
    ).readAsBytes();
    final transcript = await whisper.doInference(bytes);
    expect(transcript, 'The rain in Spain falls mainly on the plane.');
  });

  test('Whisper keeps the first sentence when speech starts at 0 s', () async {
    // Greedy decoding starts this clip at "How are you doing?", the second
    // sentence. Beam search keeps the first one.
    final rain = await File(
      'test/data/audio_sample_ac1_ar16000.pcm',
    ).readAsBytes();
    final talk = await File('test/data/talkovergpt.pcm').readAsBytes();
    final clip = BytesBuilder(copy: false);
    for (var i = 0; i < 3; i++) {
      clip
        ..add(rain)
        ..add(talk);
    }
    final bytes = Uint8List.sublistView(clip.takeBytes(), 0, 28 * 32000);
    final transcript = await whisper.doInference(bytes);
    expect(transcript, startsWith('The rain in Spain falls mainly'));
    expect(transcript, contains('How are you doing?'));
  });

  test('Whisper transcribes a tongue twister', () async {
    final bytes = await File(
      'test/data/woodchuck_ac1_ar16000.pcm',
    ).readAsBytes();
    expect(
      await whisper.doInference(bytes),
      'How much wood could a wood chuck chuck if a wood chuck could chuck wood?',
    );
  });

  test('Whisper rejects more than 30 seconds of audio', () async {
    final bytes = Uint8List(30 * 32000 + 2);
    await expectLater(whisper.doInference(bytes), throwsArgumentError);
    // The isolate still works afterwards.
    expect(
      await whisper.doInference(
        await File('test/data/audio_sample_ac1_ar16000.pcm').readAsBytes(),
      ),
      'The rain in Spain falls mainly on the plane.',
    );
  });

  // Whisper base and small are not in Git. Set FONNX_WHISPER_DIR to a
  // directory with whisper_<size>_encoder.onnx and whisper_<size>_decoder.onnx.
  final largerDirectory = Platform.environment['FONNX_WHISPER_DIR'];
  for (final (name, bundle, expected) in [
    (
      'base',
      WhisperBundle.base,
      'The rain in Spain falls mainly on the plane.',
    ),
    (
      'small',
      WhisperBundle.small,
      'The rain in Spain falls mainly on the plane.',
    ),
  ]) {
    test('Whisper $name works', () async {
      final model = WhisperNative(bundle(largerDirectory!));
      final bytes = await File(
        'test/data/audio_sample_ac1_ar16000.pcm',
      ).readAsBytes();
      expect(await model.doInference(bytes), expected);
    }, skip: largerDirectory == null ? 'FONNX_WHISPER_DIR is not set' : false);
  }

  group('close', () {
    const rain = 'The rain in Spain falls mainly on the plane.';
    final tiny = WhisperBundle.tiny('example/assets/models/whisper');
    late Uint8List bytes;
    setUpAll(() async {
      bytes = await File(
        'test/data/audio_sample_ac1_ar16000.pcm',
      ).readAsBytes();
    });

    /// Loads tiny, then [other], then tiny.
    Future<void> switchTo(WhisperBundle other) async {
      for (final bundle in [tiny, other, tiny]) {
        final model = Whisper.load(bundle);
        expect(model.bundle, bundle);
        expect(await model.doInference(bytes), rain);
        final different = bundle == tiny ? other : tiny;
        expect(() => Whisper.load(different), throwsStateError);
        await model.close();
        await expectLater(model.doInference(bytes), throwsStateError);
      }
    }

    test('lets another bundle load', () async {
      // The same model at other paths, because base is not in CI.
      final directory = await Directory.systemTemp.createTemp('fonnx_whisper');
      addTearDown(() => directory.delete(recursive: true));
      final other = WhisperBundle.tiny(directory.path);
      await File(tiny.encoderPath).copy(other.encoderPath);
      await File(tiny.decoderPath).copy(other.decoderPath);
      await switchTo(other);
    });

    test(
      'lets another size load',
      () => switchTo(WhisperBundle.base(largerDirectory!)),
      skip: largerDirectory == null ? 'FONNX_WHISPER_DIR is not set' : false,
    );

    test('waits for the transcriptions in the queue', () async {
      final model = Whisper.load(tiny);
      final done = <String>[];
      final transcripts = [
        for (var i = 0; i < 2; i++)
          model.doInference(bytes).whenComplete(() => done.add('$i')),
      ];
      final closing = model.close().then((_) => done.add('close'));
      await expectLater(model.doInference(bytes), throwsStateError);
      expect(await Future.wait(transcripts), [rain, rain]);
      await closing;
      expect(done, ['0', '1', 'close']);
    });

    test('works before the first transcription, and twice', () async {
      final model = Whisper.load(tiny);
      await model.close();
      final next = Whisper.load(tiny);
      expect(next, isNot(same(model)));
      // The second close of the old instance does not affect the new one.
      await model.close();
      expect(Whisper.load(tiny), same(next));
      await next.close();
      await expectLater(next.doInference(bytes), throwsStateError);
    });

    test('works after a failed load', () async {
      final model = Whisper.load(WhisperBundle.tiny('missing'));
      await expectLater(model.doInference(bytes), throwsException);
      await model.close();
      final next = Whisper.load(tiny);
      expect(await next.doInference(bytes), rain);
      await next.close();
    });
  });

  test('Whisper performance', () async {
    final bytes = await File(
      'test/data/audio_sample_ac1_ar16000.pcm',
    ).readAsBytes();
    const iterations = 3;
    final Stopwatch sw = Stopwatch();
    for (var i = 0; i < iterations; i++) {
      if (i == 1) {
        sw.start();
      }
      await whisper.doInference(bytes);
    }
    sw.stop();
    print('Whisper performance:');
    final average =
        sw.elapsedMilliseconds.toDouble() / (iterations - 1).toDouble();
    print('  Average: ${average.toStringAsFixed(0)} ms');
    print('  Total: ${sw.elapsedMilliseconds} ms');
    final fileDurationMs = bytes.length / 32;
    final speedMultiplier = fileDurationMs / average;
    print('  Speed multiplier: ${speedMultiplier.toStringAsFixed(2)}x');
  });
}
