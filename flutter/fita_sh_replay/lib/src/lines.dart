// How wide the block of a line of text is. The real width would tell how many characters a short secret has (a code, the
// end of a card), so it grows in steps of several characters: from one character to seven or so, the block is the same.

import 'dart:math';
import 'dart:ui' show Rect;

// the step, in heights of the line: a digit takes a little under half of one
const _step = 3.5;
// how much of the line's height the block takes
const _fill = 0.62;

/// The block of the [line], in the [box] it is in: the side of the box it is next to is the one that stays, or its
/// middle. It may go past the text's own box, which is often as wide as the text.
Rect blockOf(Rect line, Rect box) {
  final step = max(1.0, line.height * _step);
  final width = max(1, (max(line.width, 1) / step).ceil()) * step;
  final before = line.left - box.left;
  final after = box.right - line.right;
  final from = (before - after).abs() <= 2
      ? (box.left + box.right - width) / 2
      : before < after
      ? line.left
      : line.right - width;
  final cut = line.height * (1 - _fill) / 2;
  return Rect.fromLTRB(from, line.top + cut, from + width, line.bottom - cut);
}
