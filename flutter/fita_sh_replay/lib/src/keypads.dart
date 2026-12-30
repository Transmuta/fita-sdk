// The keypads an app draws by itself (for a PIN, for an amount). Where the finger goes down on one tells what was typed,
// so a touch there does not go, and the keys are all of the same grey, also the one being pressed.

import 'dart:ui' show Rect;

/// What the text of something that can be touched makes of it.
enum Label {
  /// Its text is a single character.
  one,

  /// It has no text at all: a drawing, maybe of a digit.
  none,

  /// It has a text, which is no key.
  more,
}

/// Something that can be touched, and may be a key.
class Key {
  /// Where it is, and what its text makes of it.
  const Key(this.area, this.label);

  /// Where it is.
  final Rect area;

  /// What its text makes of it.
  final Label label;
}

const _enough = 6;
const _grid = 9;

/// What a key with this [text] is. Like the ones of a phone, `2` with `ABC` below counts as a single one.
Label labelOf(String text) {
  final pieces = text.split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
  if (pieces.isEmpty) return Label.none;
  final rest = pieces.skip(1).fold(0, (n, p) => n + p.length);
  return pieces.first.runes.length == 1 && rest <= 4 ? Label.one : Label.more;
}

/// Whether the two have about the same size.
bool isLike(Rect a, Rect b) => (a.width - b.width).abs() * 6 <= a.width && (a.height - b.height).abs() * 6 <= a.height;

/// The places of the keypads among [keys].
List<Rect> findKeypads(List<Key> keys) {
  final ones = [
    for (final k in keys)
      if (k.label == Label.one) k.area,
  ];
  // no single character is touched without being hidden, even one alone
  final found = ones.length < _enough ? ones : [_around(ones, keys)];
  final drawn = [
    for (final k in keys)
      if (k.label != Label.more) k.area,
  ];
  for (final each in drawn) {
    final same = [
      for (final k in drawn)
        if (isLike(each, k)) k,
    ];
    if (same.length >= _grid && _isGrid(same)) return [...found, _around(same, keys)];
  }
  return found;
}

// with the delete and the confirm keys, which are beside the others and have no digit
Rect _around(List<Rect> pad, List<Key> all) {
  final key = pad.first;
  final whole = pad.reduce((a, b) => a.expandToInclude(b));
  final reach = whole.inflate(key.shortestSide / 2);
  bool isSmall(Rect a) => a.height <= key.height * 2 && a.width <= key.width * 3;
  return all
      .where((k) => k.area.overlaps(reach) && isSmall(k.area))
      .fold(whole, (out, k) => out.expandToInclude(k.area));
}

// at least three rows and three columns
bool _isGrid(List<Rect> keys) {
  int places(Iterable<double> at, double near) {
    final found = <double>[];
    for (final a in at) {
      if (!found.any((p) => (p - a).abs() <= near)) found.add(a);
    }
    return found.length;
  }

  final columns = places(keys.map((k) => k.left), keys.first.width / 2);
  final rows = places(keys.map((k) => k.top), keys.first.height / 2);
  return columns >= 3 && columns <= 6 && rows >= 3 && columns * rows <= keys.length * 2;
}
