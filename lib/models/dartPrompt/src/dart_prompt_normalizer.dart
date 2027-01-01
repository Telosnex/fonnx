import 'nfkc_table.dart';

/// A normalized text, and where each part of it came from.
final class DartPromptNormalizedText {
  const DartPromptNormalizedText(this.text, this.origins);

  final String text;

  /// For each UTF-16 unit of [text], the UTF-16 offset in the source of the
  /// character that it came from.
  final List<int> origins;
}

/// The normalizer in the `tokenizer.json` of DART-Prompt, without its last
/// step (" " becomes "▁"). It shows the model what hidden characters say:
///
/// 1. Terminal color codes go away. The marks of terminal links become " ".
/// 2. Tag characters (U+E0020 to U+E007E) and variation selectors
///    (U+E0110 to U+E016E) become the ASCII that they can hide.
/// 3. NFKC.
/// 4. Invisible characters and some combining overlays go away.
DartPromptNormalizedText normalizeDartPrompt(String source) {
  var points = <int>[];
  var origins = <int>[];
  var simple = true;
  var offset = 0;
  for (final rune in source.runes) {
    points.add(rune);
    origins.add(offset);
    offset += rune > 0xFFFF ? 2 : 1;
    if (rune > 0x7E || rune == _escape || rune == _bell) simple = false;
  }
  if (simple) return DartPromptNormalizedText(source, origins);

  if (points.contains(_escape) || points.contains(_bell)) {
    for (final step in _terminalSteps) {
      final outPoints = <int>[], outOrigins = <int>[];
      var i = 0;
      while (i < points.length) {
        final length = step.match(points, i);
        if (length == 0) {
          outPoints.add(points[i]);
          outOrigins.add(origins[i]);
          i++;
          continue;
        }
        if (step.leavesSpace) {
          outPoints.add(0x20);
          outOrigins.add(origins[i]);
        }
        i += length;
      }
      points = outPoints;
      origins = outOrigins;
    }
  }

  for (var i = 0; i < points.length; i++) {
    final c = points[i];
    if (c >= 0xE0020 && c <= 0xE007E) points[i] = c - 0xE0000;
    if (c >= 0xE0110 && c <= 0xE016E) points[i] = c - 0xE00F0;
  }

  final composed = _nfkc(points, origins);
  final text = StringBuffer();
  final units = <int>[];
  for (var i = 0; i < composed.points.length; i++) {
    final c = composed.points[i];
    if (_isRemoved(c)) continue;
    text.writeCharCode(c);
    units.add(composed.origins[i]);
    if (c > 0xFFFF) units.add(composed.origins[i]);
  }
  return DartPromptNormalizedText(text.toString(), units);
}

const _escape = 0x1B;
const _bell = 0x07;

final class _TerminalStep {
  const _TerminalStep(this.match, {required this.leavesSpace});

  /// The length of the match at a position, or 0.
  final int Function(List<int> points, int i) match;
  final bool leavesSpace;
}

bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

int _at(List<int> points, int i) => i < points.length ? points[i] : -1;

/// In this order: `ESC [ [0-9;:]* m`, `ESC \ | BEL`, `ESC ] [0-9]* ;?`, `ESC`.
final _terminalSteps = [
  _TerminalStep(leavesSpace: false, (p, i) {
    if (p[i] != _escape || _at(p, i + 1) != 0x5B) return 0;
    var end = i + 2;
    while (_isDigit(_at(p, end)) ||
        _at(p, end) == 0x3A ||
        _at(p, end) == 0x3B) {
      end++;
    }
    return _at(p, end) == 0x6D ? end + 1 - i : 0;
  }),
  _TerminalStep(leavesSpace: true, (p, i) {
    if (p[i] == _bell) return 1;
    return p[i] == _escape && _at(p, i + 1) == 0x5C ? 2 : 0;
  }),
  _TerminalStep(leavesSpace: true, (p, i) {
    if (p[i] != _escape || _at(p, i + 1) != 0x5D) return 0;
    var end = i + 2;
    while (_isDigit(_at(p, end))) {
      end++;
    }
    if (_at(p, end) == 0x3B) end++;
    return end - i;
  }),
  _TerminalStep(leavesSpace: false, (p, i) => p[i] == _escape ? 1 : 0),
];

bool _isRemoved(int c) =>
    c == 0xAD ||
    c == 0x305 ||
    (c >= 0x331 && c <= 0x338) ||
    c == 0x180E ||
    (c >= 0x200B && c <= 0x200F) ||
    (c >= 0x202A && c <= 0x202E) ||
    (c >= 0x2060 && c <= 0x2064) ||
    (c >= 0x2066 && c <= 0x2069) ||
    (c >= 0x20D0 && c <= 0x20FF) ||
    (c >= 0xFE00 && c <= 0xFE0F) ||
    c == 0xFEFF ||
    (c >= 0xE0000 && c <= 0xE007F) ||
    (c >= 0xE0100 && c <= 0xE01EF);

final class _Points {
  const _Points(this.points, this.origins);
  final List<int> points;
  final List<int> origins;
}

Iterable<List<String>> _entries(String table) => table
    .split(';')
    .where((entry) => entry.isNotEmpty)
    .map((entry) => entry.split('='));

int _hex(String value) => int.parse(value, radix: 16);

final Map<int, List<int>> _decompositions = {
  for (final e in _entries(nfkcDecompositions))
    _hex(e[0]): [for (final c in e[1].split(' ')) _hex(c)],
};

final Map<int, int> _classes = {
  for (final e in _entries(nfkcCombiningClasses)) _hex(e[0]): _hex(e[1]),
};

/// A pair of code points as one key. Arithmetic, not shifts: on web, shifts
/// truncate to 32 bits.
int _pair(int first, int second) => first * 0x110000 + second;

final Map<int, int> _compositions = {
  for (final e in _entries(nfkcCompositions))
    _pair(_hex(e[0].split(' ')[0]), _hex(e[0].split(' ')[1])): _hex(e[1]),
};

const _sBase = 0xAC00, _lBase = 0x1100, _vBase = 0x1161, _tBase = 0x11A7;
const _lCount = 19, _vCount = 21, _tCount = 28;
const _sCount = _lCount * _vCount * _tCount;

/// NFKC that keeps the origin of each code point. A composed character has
/// the origin of its first part.
_Points _nfkc(List<int> source, List<int> sourceOrigins) {
  final points = <int>[], origins = <int>[], classes = <int>[];
  void add(int c, int origin) {
    final k = _classes[c] ?? 0;
    var at = points.length;
    // Marks go in class order, and stay after their starter.
    if (k != 0) {
      while (at > 0 && classes[at - 1] > k) {
        at--;
      }
    }
    points.insert(at, c);
    origins.insert(at, origin);
    classes.insert(at, k);
  }

  for (var i = 0; i < source.length; i++) {
    final c = source[i], origin = sourceOrigins[i];
    final s = c - _sBase;
    if (s >= 0 && s < _sCount) {
      add(_lBase + s ~/ (_vCount * _tCount), origin);
      add(_vBase + (s % (_vCount * _tCount)) ~/ _tCount, origin);
      if (s % _tCount != 0) add(_tBase + s % _tCount, origin);
      continue;
    }
    final parts = _decompositions[c];
    if (parts == null) {
      add(c, origin);
    } else {
      for (final part in parts) {
        add(part, origin);
      }
    }
  }

  final out = <int>[], outOrigins = <int>[];
  var starter = -1;
  var lastClass = 0;
  for (var i = 0; i < points.length; i++) {
    final c = points[i], k = classes[i];
    if (starter >= 0) {
      // Nothing between the starter and c, or only marks of lower classes.
      final adjacent = starter == out.length - 1;
      if (adjacent || (lastClass < k && lastClass != 0)) {
        final composite = _compose(out[starter], c);
        if (composite != null) {
          out[starter] = composite;
          continue;
        }
      }
    }
    if (k == 0) starter = out.length;
    lastClass = k;
    out.add(c);
    outOrigins.add(origins[i]);
  }
  return _Points(out, outOrigins);
}

int? _compose(int a, int b) {
  final l = a - _lBase, v = b - _vBase;
  if (l >= 0 && l < _lCount && v >= 0 && v < _vCount) {
    return _sBase + (l * _vCount + v) * _tCount;
  }
  final s = a - _sBase, t = b - _tBase;
  if (s >= 0 && s < _sCount && s % _tCount == 0 && t > 0 && t < _tCount) {
    return a + t;
  }
  return _compositions[_pair(a, b)];
}
