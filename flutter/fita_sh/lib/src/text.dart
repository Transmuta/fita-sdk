// The SDK's text: what goes out is always valid Unicode (contract/text.json), and the date, always in the same form.
//
// Dart stores text in UTF-16, and an emoji takes two positions: a cut in the middle of it leaves a half, and the app
// can also send one like that. `jsonEncode` writes it as a lone `\ud83d`, which Dart reads back, but Fita rejects:
// the whole request, with the good items of the batch.

import 'dart:convert';

/// The start of the text, up to [max] positions, without leaving half a character at the end.
String cut(String text, int max) {
  if (text.length <= max) return text;
  final half = max > 0 && text.codeUnitAt(max - 1) & 0xfc00 == 0xd800;
  return text.substring(0, half ? max - 1 : max);
}

/// The first text in [values] that is not empty, without the spaces at the ends.
String? firstText(List<String?> values) {
  for (final v in values) {
    final text = v?.trim() ?? '';
    if (text.isNotEmpty) return text;
  }
  return null;
}

/// The time [millis] (ms since 1970) in ISO 8601, in UTC, with milliseconds.
String iso(int millis) => DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true).toIso8601String();

// one JSON escape at a time, so that a backslash written in the text (`\\ud83d`) does not look like a half: the
// whole pair, the half alone, or any other
final _escape = RegExp(
  r'\\(?:ud[89ab][0-9a-f]{2}\\ud[c-f][0-9a-f]{2}|(ud[89a-f][0-9a-f]{2})|.)',
  caseSensitive: false,
  dotAll: true,
);

/// [value] in JSON and in UTF-8, with each half of a character replaced by U+FFFD. Every body that leaves the SDK
/// goes through here.
List<int> encodeJson(Object? value) {
  final json = jsonEncode(value);
  if (!json.contains(r'\ud')) return utf8.encode(json);
  return utf8.encode(json.replaceAllMapped(_escape, (m) => m[1] == null ? m[0]! : r'\ufffd'));
}
