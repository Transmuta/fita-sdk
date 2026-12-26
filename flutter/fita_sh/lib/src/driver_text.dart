// What a database or a plugin writes of the user's data in the text of its error, and never leaves the app: sqflite
// puts the SQL and its arguments after the message, sqlite3 (and drift over it) the statement and its parameters,
// Android the statement it could not compile, Postgres the values of the row, and a PlatformException its `details`,
// which may hold anything. An app that writes `'failed: $e'` in a log sends the same text, so it is cleaned in every
// text. The error's code goes apart (`error_details.dart`).
//
// Only searches that move forward, without going back: the text comes from outside.

import 'redact.dart' show redacted;

// what comes after each of these is the statement, with no end that can be told from the rest of the text
const _statements = [") sql '", ', while compiling: ', 'Causing statement: ', 'Causing statement (at position '];

final _afterKey = RegExp(r'\) (?:already exists|is not present|is still referenced|conflicts with)');
final _afterRow = RegExp(r'\)\.');

// A value the database quotes: where the sentence starts and where, in it, the value does. The quote that closes the
// value is one that ends the sentence, for the value can have quotes of its own.
const _quoted = [
  ('unrecognized token', ': "'),
  ('invalid input ', ': "'),
  ('value out of range', ': "'),
  ('malformed array literal', ': "'),
];
final _afterQuoted = RegExp(r'"(?=$|[\n):]|, SQL| (?:detail|hint|table|column|constraint|position|where):)');
final _outOfRange = RegExp(r'value "[^"]*" is out of range');

// the piece of the statement that was not understood: a word of SQL stays, and a value does not
final _afterNear = RegExp(r'"(?=$|[\s):,])');
final _keyword = RegExp(r'^(?:[A-Za-z_]+|[(),;*=.?])?$');

// `PlatformException(code, message, details, stack)`: with both empty, there is nothing to hide
const _plugin = 'PlatformException(';
const _emptyDetails = ', null, null';

/// The [text] without the values of the row, the statement and a plugin's details.
String hideRow(String text) {
  var out = text;
  var cut = -1;
  for (final mark in _statements) {
    final at = out.indexOf(mark);
    if (at >= 0 && (cut < 0 || at + mark.length < cut)) cut = at + mark.length;
  }
  if (cut >= 0) out = '${out.substring(0, cut)}$redacted';
  if (out.contains(')=(')) out = _hide(out, 'Key (', ')=(', _afterKey);
  if (out.contains('Failing row contains (')) out = _hide(out, 'Failing row contains (', '', _afterRow);
  if (out.contains(_plugin)) out = _hideDetails(out);
  if (!out.contains('"')) return out;
  for (final (start, open) in _quoted) {
    if (out.contains(start)) out = _hide(out, start, open, _afterQuoted);
  }
  if (out.contains('" is out of range')) out = out.replaceAll(_outOfRange, 'value "$redacted" is out of range');
  if (out.contains('syntax error')) out = _hide(out, 'near "', '', _afterNear, keep: _keyword.hasMatch);
  return out;
}

// The message can have commas of its own, and is cut at the first one: what comes next may already be the details.
String _hideDetails(String text) {
  final code = text.indexOf(', ', text.indexOf(_plugin) + _plugin.length);
  final end = text.lastIndexOf(')');
  if (code < 0 || end < code || text.substring(code, end).endsWith(_emptyDetails)) return text;
  final message = text.indexOf(', ', code + 2);
  return message < 0 || message > end ? text : '${text.substring(0, message + 2)}$redacted${text.substring(end)}';
}

// hides what is between the `open` that follows `start` and the `end`; without it, what is left of the text
String _hide(String text, String start, String open, RegExp end, {bool Function(String value)? keep}) {
  final out = StringBuffer();
  var from = 0;
  while (true) {
    final at = text.indexOf(start, from);
    if (at < 0) break;
    var value = text.indexOf(open, at + start.length);
    if (value < 0) break;
    value += open.length;
    final to = end.allMatches(text, value).firstOrNull?.start ?? text.length;
    out
      ..write(text.substring(from, value))
      ..write(keep != null && keep(text.substring(value, to)) ? text.substring(value, to) : redacted);
    from = to;
  }
  return from == 0 ? text : (out..write(text.substring(from))).toString();
}
