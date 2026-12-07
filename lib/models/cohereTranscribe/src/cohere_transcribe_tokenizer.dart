import 'dart:convert';

/// Decodes the token IDs of Cohere Transcribe with its `tokenizer.json`: a
/// SentencePiece-style BPE vocabulary with byte fallback.
///
/// It does what the file's decoder does: special tokens are skipped, `▁`
/// becomes a space, `<0xNN>` tokens are UTF-8 bytes, and one leading space
/// is removed.
final class CohereTranscribeTokenizer {
  CohereTranscribeTokenizer._(this._pieces, this._special);

  factory CohereTranscribeTokenizer.parse(String json) {
    final t = jsonDecode(json) as Map<String, dynamic>;
    final model = t['model'] as Map<String, dynamic>;
    if (model['type'] != 'BPE' || model['byte_fallback'] != true) {
      throw const FormatException('Unsupported Cohere Transcribe tokenizer');
    }
    final vocab = (model['vocab'] as Map<String, dynamic>).cast<String, int>();
    final pieces = List<String>.filled(vocab.length, '');
    for (final MapEntry(:key, :value) in vocab.entries) {
      pieces[value] = key;
    }
    final special = <int>{
      for (final added in (t['added_tokens'] as List).cast<Map>())
        if (added['special'] == true) added['id'] as int,
    };
    return CohereTranscribeTokenizer._(pieces, special);
  }

  final List<String> _pieces;
  final Set<int> _special;

  int get vocabularySize => _pieces.length;

  String piece(int id) => _pieces[id];

  String decode(Iterable<int> ids) {
    final bytes = <int>[];
    for (final id in ids) {
      if (id < 0 || id >= _pieces.length || _special.contains(id)) continue;
      final piece = _pieces[id];
      final byte = _byteFallback(piece);
      if (byte != null) {
        bytes.add(byte);
      } else {
        bytes.addAll(utf8.encode(piece.replaceAll('▁', ' ')));
      }
    }
    final text = utf8.decode(bytes, allowMalformed: true);
    return text.startsWith(' ') ? text.substring(1) : text;
  }

  static int? _byteFallback(String piece) {
    if (piece.length != 6 || !piece.startsWith('<0x') || !piece.endsWith('>')) {
      return null;
    }
    return int.tryParse(piece.substring(3, 5), radix: 16);
  }
}
