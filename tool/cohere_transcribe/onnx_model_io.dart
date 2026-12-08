/// Reads the inputs, outputs and operator sets of an ONNX model, without an
/// ONNX library, as the `model_io.json` of a Cohere Transcribe bundle has
/// them.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'onnx_wire.dart';

/// The names of TensorProto.DataType, by value.
const _kDataTypes = <int, String>{
  1: 'FLOAT',
  2: 'UINT8',
  3: 'INT8',
  4: 'UINT16',
  5: 'INT16',
  6: 'INT32',
  7: 'INT64',
  8: 'STRING',
  9: 'BOOL',
  10: 'FLOAT16',
  11: 'DOUBLE',
  12: 'UINT32',
  13: 'UINT64',
  14: 'COMPLEX64',
  15: 'COMPLEX128',
  16: 'BFLOAT16',
};

/// The interface of [model], a ModelProto: `inputs` and `outputs`, each a
/// list of `name`, `dtype` and `shape`, and `opsets`, the version of each
/// operator set by domain. A graph input that is also an initializer is not
/// an input.
Map<String, Object> onnxModelIo(Uint8List model) {
  Uint8List? graph;
  final opsets = <String, int>{};
  for (final field in _fields(model)) {
    switch (field.number) {
      case 7: // graph
        graph = field.bytes;
      case 8: // opset_import: domain 1, version 2.
        var domain = '';
        var version = 0;
        for (final f in _fields(field.bytes!)) {
          if (f.number == 1) domain = utf8.decode(f.bytes!);
          if (f.number == 2) version = f.value!;
        }
        opsets[domain.isEmpty ? 'ai.onnx' : domain] = version;
    }
  }
  if (graph == null) throw const FormatException('No graph');
  final inputs = <Map<String, Object>>[];
  final outputs = <Map<String, Object>>[];
  final initializers = <String>{};
  for (final field in _fields(graph)) {
    switch (field.number) {
      case 5: // initializer: name 8.
        for (final f in _fields(field.bytes!)) {
          if (f.number == 8) initializers.add(utf8.decode(f.bytes!));
        }
      case 11: // input
        inputs.add(_valueInfo(field.bytes!));
      case 12: // output
        outputs.add(_valueInfo(field.bytes!));
    }
  }
  return {
    'inputs': [
      for (final input in inputs)
        if (!initializers.contains(input['name'])) input,
    ],
    'outputs': outputs,
    'opsets': opsets,
  };
}

/// A ValueInfoProto: name 1, type 2. TypeProto: tensor_type 1.
/// TypeProto.Tensor: elem_type 1, shape 2. TensorShapeProto: dim 1.
/// Dimension: dim_value 1, dim_param 2.
Map<String, Object> _valueInfo(Uint8List bytes) {
  var name = '';
  var dtype = 'UNDEFINED';
  final shape = <Object>[];
  for (final field in _fields(bytes)) {
    if (field.number == 1) name = utf8.decode(field.bytes!);
    if (field.number != 2) continue;
    for (final type in _fields(field.bytes!)) {
      if (type.number != 1) {
        throw FormatException('$name is not a tensor');
      }
      for (final tensor in _fields(type.bytes!)) {
        if (tensor.number == 1) {
          dtype = _kDataTypes[tensor.value] ?? '${tensor.value}';
        }
        if (tensor.number != 2) continue;
        for (final dim in _fields(tensor.bytes!)) {
          if (dim.number != 1) continue;
          Object value = '?';
          for (final d in _fields(dim.bytes!)) {
            if (d.number == 1) value = d.value!;
            if (d.number == 2) value = utf8.decode(d.bytes!);
          }
          shape.add(value);
        }
      }
    }
  }
  return {'name': name, 'dtype': dtype, 'shape': shape};
}

/// A field of a message: [value] for a varint, [bytes] for a length.
final class _Field {
  _Field(this.number, {this.value, this.bytes});

  final int number;
  final int? value;
  final Uint8List? bytes;
}

Iterable<_Field> _fields(Uint8List message) sync* {
  final reader = OnnxWireReader(message);
  while (!reader.done) {
    final tag = reader.varint();
    switch (tag & 7) {
      case 0:
        yield _Field(tag >> 3, value: reader.varint());
      case 2:
        yield _Field(tag >> 3, bytes: reader.take(reader.varint()));
      default:
        reader.skip(tag & 7);
    }
  }
}
