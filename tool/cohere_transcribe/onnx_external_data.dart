/// Changes the weights file that an ONNX model names, without an ONNX
/// library: the tool walks the protobuf wire format of the messages that can
/// hold a tensor, and changes the value of each `location` entry of a
/// tensor's `external_data`. All other bytes are copied unchanged.
library;

import 'dart:convert';
import 'dart:typed_data';

/// The result of [renameExternalData].
final class RenamedExternalData {
  const RenamedExternalData(this.bytes, this.tensors);

  final Uint8List bytes;

  /// The number of tensors whose location changed.
  final int tensors;
}

/// The protobuf message types of onnx.proto3 that lead to a TensorProto.
enum _Message {
  model,
  graph,
  node,
  attribute,
  function,
  tensor,
  sparseTensor,
  stringStringEntry,
}

/// For each message type, the fields that hold a message that can lead to a
/// TensorProto, by field number.
const _kChildren = <_Message, Map<int, _Message>>{
  // ModelProto: graph, functions.
  _Message.model: {7: _Message.graph, 25: _Message.function},
  // GraphProto: node, initializer, sparse_initializer.
  _Message.graph: {
    1: _Message.node,
    5: _Message.tensor,
    15: _Message.sparseTensor,
  },
  // NodeProto: attribute.
  _Message.node: {5: _Message.attribute},
  // AttributeProto: t, g, tensors, graphs, sparse_tensor, sparse_tensors.
  _Message.attribute: {
    5: _Message.tensor,
    6: _Message.graph,
    10: _Message.tensor,
    11: _Message.graph,
    22: _Message.sparseTensor,
    23: _Message.sparseTensor,
  },
  // FunctionProto: node.
  _Message.function: {7: _Message.node},
  // TensorProto: external_data.
  _Message.tensor: {13: _Message.stringStringEntry},
  // SparseTensorProto: values, indices.
  _Message.sparseTensor: {1: _Message.tensor, 2: _Message.tensor},
  _Message.stringStringEntry: {},
};

/// Returns [model] with each external-data location [from] changed to [to].
/// Throws if a tensor names another file, or if none names [from].
RenamedExternalData renameExternalData(
  Uint8List model, {
  required String from,
  required String to,
}) {
  final state = _State(from, to);
  final bytes = _rewrite(model, _Message.model, state);
  if (state.renamed == 0) {
    throw FormatException('No tensor has its weights in $from');
  }
  return RenamedExternalData(bytes, state.renamed);
}

final class _State {
  _State(this.from, this.to);

  final String from;
  final String to;
  var renamed = 0;
}

Uint8List _rewrite(Uint8List bytes, _Message type, _State state) {
  if (type == _Message.stringStringEntry) return _rewriteEntry(bytes, state);
  final children = _kChildren[type]!;
  final out = BytesBuilder(copy: false);
  final reader = _Reader(bytes);
  var changed = false;
  while (!reader.done) {
    final start = reader.offset;
    final tag = reader.varint();
    final field = tag >> 3;
    final wire = tag & 7;
    final child = children[field];
    if (wire == 2 && child != null) {
      final length = reader.varint();
      final body = reader.take(length);
      final rewritten = _rewrite(body, child, state);
      if (!identical(rewritten, body)) changed = true;
      out
        ..add(_varint(tag))
        ..add(_varint(rewritten.length))
        ..add(rewritten);
    } else {
      reader.skip(wire);
      out.add(Uint8List.sublistView(bytes, start, reader.offset));
    }
  }
  return changed ? out.takeBytes() : bytes;
}

/// A StringStringEntryProto: key = 1, value = 2.
Uint8List _rewriteEntry(Uint8List bytes, _State state) {
  String? key;
  String? value;
  final reader = _Reader(bytes);
  while (!reader.done) {
    final tag = reader.varint();
    if (tag & 7 != 2) {
      reader.skip(tag & 7);
      continue;
    }
    final text = utf8.decode(reader.take(reader.varint()));
    switch (tag >> 3) {
      case 1:
        key = text;
      case 2:
        value = text;
    }
  }
  if (key != 'location') return bytes;
  if (value != state.from) {
    throw FormatException('A tensor has its weights in $value');
  }
  state.renamed++;
  final keyBytes = utf8.encode(key!);
  final valueBytes = utf8.encode(state.to);
  return (BytesBuilder(copy: false)
        ..add(_varint(1 << 3 | 2))
        ..add(_varint(keyBytes.length))
        ..add(keyBytes)
        ..add(_varint(2 << 3 | 2))
        ..add(_varint(valueBytes.length))
        ..add(valueBytes))
      .takeBytes();
}

Uint8List _varint(int value) {
  final out = <int>[];
  var v = value;
  while (v >= 0x80) {
    out.add((v & 0x7f) | 0x80);
    v >>= 7;
  }
  out.add(v);
  return Uint8List.fromList(out);
}

final class _Reader {
  _Reader(this.bytes);

  final Uint8List bytes;
  var offset = 0;

  bool get done => offset >= bytes.length;

  int varint() {
    var result = 0;
    var shift = 0;
    while (true) {
      if (offset >= bytes.length) throw const FormatException('Truncated');
      final byte = bytes[offset++];
      result |= (byte & 0x7f) << shift;
      if (byte < 0x80) return result;
      shift += 7;
      if (shift > 63) throw const FormatException('Bad varint');
    }
  }

  Uint8List take(int length) {
    if (length < 0 || offset + length > bytes.length) {
      throw const FormatException('Truncated');
    }
    final view = Uint8List.sublistView(bytes, offset, offset + length);
    offset += length;
    return view;
  }

  void skip(int wire) {
    switch (wire) {
      case 0:
        varint();
      case 1:
        take(8);
      case 2:
        take(varint());
      case 5:
        take(4);
      default:
        throw FormatException('Unsupported wire type $wire');
    }
  }
}
