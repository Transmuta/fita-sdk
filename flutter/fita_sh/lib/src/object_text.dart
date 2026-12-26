// The object the app turned into text before sending: the `toString` of a map (`{password: x, id: 7}`), of a
// record (`(id: 7, password: x)`) or of a class (`User(password: x)`), a `jsonEncode` in the message, the dump
// another language wrote.
//
// The field name is right there, in the middle of the text, and the value is hidden by the same rule as fields
// (`Policy.isSecretName`). The rule is the one in `contract/redact.json`, in `objects_about`. It is a single pass,
// forward, without a regular expression: the cost is linear on a text that comes from outside.

import 'policy.dart';
import 'redact.dart' show redacted;

const _space = 0x20;
const _backslash = 0x5c;
const _openBracket = 0x5b;
const _closeBracket = 0x5d;
const _openBrace = 0x7b;
const _closeBrace = 0x7d;
const _openParen = 0x28;
const _comma = 0x2c;
const _colon = 0x3a;
const _equals = 0x3d;

/// The [text] with the value of each field with a secret name, according to the [policy], hidden.
String hideObjects(String text, Policy policy) => _ObjectText(text, policy)._hide();

/// Where the quote that starts at [i] is, after the backslashes of a JSON inside another, or -1.
int quoteAt(String text, int i) {
  final at = _skip(text, i, _backslash);
  return at < text.length && _isQuote(text.codeUnitAt(at)) ? at : -1;
}

final _number = RegExp(r'^-?[0-9]+(?:\.[0-9]+)?$');

/// What a value written without quotes is: `true` and `false` (`True`, in Python), a number, or the text itself. What
/// comes after it in a sentence or closes the object (`500,`, `500}`) is not part of it.
Object bareValue(String text) {
  var end = text.length;
  while (end > 0 && ',;)}]'.contains(text[end - 1])) {
    end--;
  }
  final value = text.substring(0, end);
  if (value.length <= 5) {
    final word = value.toLowerCase();
    if (word == 'true' || word == 'false') return word == 'true';
  }
  return _number.hasMatch(value) ? num.parse(value) : text;
}

int _skip(String text, int i, int char) {
  var at = i;
  while (at < text.length && text.codeUnitAt(at) == char) {
    at++;
  }
  return at;
}

bool _isQuote(int c) => c == 0x22 || c == 0x27;

// an ASCII letter, a digit, a hyphen or an underscore
bool _isName(int c) =>
    (c >= 0x61 && c <= 0x7a) || (c >= 0x41 && c <= 0x5a) || (c >= 0x30 && c <= 0x39) || c == 0x2d || c == 0x5f;

// what comes before a field's name
bool _opensField(int c) => c == _openBrace || c == _openBracket || c == _openParen || c == _comma;

/// The value of a field: where it starts, and what ends it when it is not quoted.
typedef _Value = ({int start, String stop});

class _ObjectText {
  _ObjectText(this._text, this._policy);

  final String _text;
  final Policy _policy;

  String _hide() {
    final out = StringBuffer();
    var from = 0;
    var i = 0;
    while (i < _text.length) {
      if (!_isName(_text.codeUnitAt(i))) {
        i++;
        continue;
      }
      final start = i;
      while (i < _text.length && _isName(_text.codeUnitAt(i))) {
        i++;
      }
      final nameEnd = i;
      final value = _valueOf(start, i);
      // the name last: it is what costs the most, and almost no word in a text is a field
      if (value == null || !_policy.isSecretName(_text.substring(start, i))) continue;
      final quote = quoteAt(_text, value.start);
      final mark = quote < 0 ? '' : _text.substring(value.start, quote + 1);
      final end = _endOf(value, quote);
      if (end == value.start) continue;
      if (quote < 0 && !_opens(value.start) && !_isSecretValue(start, nameEnd, value.start, end)) continue;
      out
        ..write(_text.substring(from, value.start))
        ..write(mark)
        ..write(redacted);
      // without the closing quote, the text was cut in the middle of the value
      if (end > 0) out.write(mark);
      from = i = end > 0 ? end : _text.length;
    }
    return from == 0 ? _text : (out..write(_text.substring(from))).toString();
  }

  // The value of the field whose name goes from `start` to `end`, or `null` when the word is not a field's name: it
  // is what separates the object from prose ("the token: expired yesterday").
  _Value? _valueOf(int start, int end) {
    final before = start > 0 ? _text.codeUnitAt(start - 1) : 0;
    final quote = quoteAt(_text, end);
    final quoted = quote >= 0 && before == _text.codeUnitAt(quote);
    final bracket = before == _openBracket && _is(end, _closeBracket); // PHP's [name] =>
    var at = _skip(_text, quoted ? quote + 1 : (bracket ? end + 1 : end), _space);
    final colon = _is(at, _colon);
    if (_text.startsWith('=>', at)) {
      at += 2;
    } else if ((colon || _is(at, _equals)) && !bracket) {
      at++;
    } else {
      return null;
    }
    // `Token::new` is a name in code, and `token == x`, a comparison
    if (_is(at, _colon) || _is(at, _equals)) return null;
    final value = _skip(_text, at, _space);
    if (value == _text.length) return null;
    if (bracket) return (start: value, stop: '\r\n');
    // `name:value` with no space is how Go writes a map; `name://`, an address
    final glued = colon && value == at && !_text.startsWith('//', value);
    final isField =
        quoted ||
        glued ||
        _opensField(before) ||
        (before == _space && start >= 2 && _opensField(_text.codeUnitAt(start - 2))) ||
        quoteAt(_text, value) >= 0;
    return isField ? (start: value, stop: quoted || glued ? ',}] \r\n' : ',}])\r\n') : null;
  }

  // with the value at hand: `true`, `false` and a count of tokens stay
  bool _isSecretValue(int start, int nameEnd, int value, int end) =>
      _policy.isSecretName(_text.substring(start, nameEnd), bareValue(_text.substring(value, end)));

  // does a list or an object start at `i`?
  bool _opens(int i) => _is(i, _openBrace) || _is(i, _openBracket);

  // is the character at `i` this one?
  bool _is(int i, int char) => i < _text.length && _text.codeUnitAt(i) == char;

  // Where the value ends; `quote` is the quote that opens it, or -1. Open and without the closing quote, -1.
  int _endOf(_Value value, int quote) {
    final start = value.start;
    if (quote >= 0) return _closingQuote(start, quote);
    if (_opens(start)) return _closingBracket(start);
    var end = start;
    while (end < _text.length && !value.stop.contains(_text[end])) {
      end++;
    }
    while (end > start && _text.codeUnitAt(end - 1) == _space) {
      end--;
    }
    return end;
  }

  // After the quote that closes the one at `quote` (with the backslashes, from `start`): the same one, with the same
  // number of backslashes before it. -1 without it.
  int _closingQuote(int start, int quote) {
    final mark = _text[quote];
    var from = quote + 1;
    while (true) {
      final i = _text.indexOf(mark, from);
      if (i < 0) return -1;
      var first = i;
      while (first > from && _text.codeUnitAt(first - 1) == _backslash) {
        first--;
      }
      if (i - first == quote - start) return i + 1;
      from = i + 1;
    }
  }

  // After the end of the list or object that starts at `start`, not counting what is inside quotes; without it, the
  // end of the text.
  int _closingBracket(int start) {
    var depth = 0;
    var i = start;
    while (i < _text.length) {
      final c = _text.codeUnitAt(i);
      if (_isQuote(c) || c == _backslash) {
        final quote = quoteAt(_text, i);
        // backslashes without a quote: skips them all at once, or each one would read again the ones left
        i = quote < 0 ? _skip(_text, i, _backslash) : _closingQuote(i, quote);
        if (i < 0) return _text.length;
        continue;
      }
      if (c == _openBrace || c == _openBracket) depth++;
      if ((c == _closeBrace || c == _closeBracket) && --depth == 0) return i + 1;
      i++;
    }
    return _text.length;
  }
}
