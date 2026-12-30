// Where a statement ends is not always certain, so a text has many readings, each one of the text as it came, and what
// any of them hides is hidden (`readings_about`, in `contract/driver_text.json`).

import 'dart:math';

import 'object_text.dart' show color;
import 'redact.dart' show redacted;

final _color = RegExp(color, caseSensitive: false);

/// What one reading left of a text: the one that came, or one as long as it, where some words are blank.
typedef Reading = ({String text, String left});

/// What any of the readings of [text] hides.
String hideAny(String text, List<Reading> Function(String text) read) {
  final spans = <(int, int)>[];
  for (final (text: own, :left) in read(text)) {
    final found = spansOf(own, left);
    if (found == null) {
      // the log of a query goes out without its colours. One inside another leaves a new one: taking them out one by one
      // could take forever
      final plain = text.replaceAll(_color, '');
      return plain != text && !plain.contains(_color) ? hideAny(plain, read) : redacted;
    }
    spans.addAll(found);
  }
  return _cut(text, spans);
}

/// The [text] with `x` in the place of each character that is not in [hidden], where each piece became the mark. The same
/// text, when nothing was hidden, or when [hidden] is of another one.
String blankHidden(String text, String hidden) {
  // the marks that were already in it are not pieces
  if (hidden == text) return text;
  final out = StringBuffer();
  var at = 0;
  for (final (from, to) in spansOf(text, hidden) ?? const <(int, int)>[]) {
    out
      ..write(text.substring(at, from))
      ..write('x' * (to - from));
    at = to;
  }
  return (out..write(text.substring(at))).toString();
}

/// Which pieces of [text] are not in [hidden], where each one became the mark, or `null` when it is another text.
List<(int, int)>? spansOf(String text, String hidden) {
  final kept = hidden.split(redacted);
  final last = kept.removeLast();
  if (kept.isEmpty) return text == last ? [] : null;
  final spans = <(int, int)>[];
  var at = 0;
  for (final (i, piece) in kept.indexed) {
    final found = i > 0
        ? text.indexOf(piece, at)
        : text.startsWith(piece)
        ? 0
        : -1;
    if (found < 0) return null;
    if (i > 0) spans.add((at, found));
    at = found + piece.length;
  }
  final end = text.length - last.length;
  if (end < at || !text.endsWith(last)) return null;
  return spans..add((at, end));
}

/// The [text] with the mark in the place of the [spans], one for the ones that touch.
String _cut(String text, List<(int, int)> spans) {
  spans.sort((a, b) => a.$1 - b.$1);
  final out = StringBuffer();
  var end = 0;
  for (final (from, to) in spans) {
    if (from > end || (from == 0 && end == 0)) {
      out
        ..write(text.substring(end, from))
        ..write(redacted);
    }
    end = max(end, to);
  }
  return (out..write(text.substring(end))).toString();
}
