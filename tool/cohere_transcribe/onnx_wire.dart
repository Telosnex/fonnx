/// The protobuf wire format, as the ONNX tools need it.
library;

import 'dart:typed_data';

/// [value] as a protobuf varint.
Uint8List onnxVarint(int value) {
  final out = <int>[];
  var v = value;
  while (v >= 0x80) {
    out.add((v & 0x7f) | 0x80);
    v >>= 7;
  }
  out.add(v);
  return Uint8List.fromList(out);
}

/// Reads the protobuf wire format.
final class OnnxWireReader {
  OnnxWireReader(this.bytes);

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
