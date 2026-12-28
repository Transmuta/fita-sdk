// The values the app wrote by hand in a statement that a library repeats in its error, or a log beside it
// (`statements_about`, in `contract/driver_text.json`): `[SQL: select … where email = '…']`. The statement stays and its
// values go. They are looked for only inside a statement, one kind of library at a time, and no search goes back.

import 'dart:math';

import 'redact.dart' show redacted;

/// A name, and not the value of who mixed up the quotes.
final nameText = RegExp(r'^[\w.$ -]+$');

/// How long what may be a word or a name is, at most.
const maxName = 300;

/// The [text] without the values in its statements.
String hideStatements(String text) {
  var out = text;
  for (final written in _written) {
    if (out.contains(written.$1)) out = _hideWritten(out, written.$1, written.$2);
  }
  if (out.contains(_dash)) out = _hideBeforeDash(out);
  return out.contains('[') ? _hideInBrackets(out) : out;
}

// ----- where the statement is -----

/// What comes before a statement, and what may come after it. With no end, it goes to the end of the text, and only
/// when it is one. A line break may be written as `\n`.
const _written = [
  ('[SQL: ', [']\n', r']\n']),
  ('Failed query: ', ['\nparams: ', r'\nparams: ']),
  ('### SQL: ', ['\n###', r'\n###']),
  (':\n', <String>[]),
  (r':\n', <String>[]),
];

String _hideWritten(String text, String start, List<String> ends) {
  final values = _Values(text);
  final found = <String, int>{};
  int end(String mark, int from) {
    final last = found[mark] ?? -1;
    return last >= from ? last : found[mark] = _indexOf(text, mark, from);
  }

  for (var i = text.indexOf(start); i >= 0;) {
    var at = i + start.length;
    // what SQLite did not understand may not even start as a statement
    if (ends.isNotEmpty || values.isStatement(at) || _endsWith(text, '": syntax error', i)) {
      at = values.read(at, ends.map((mark) => end(mark, at)).fold(text.length, min));
    }
    i = text.indexOf(start, at);
  }
  return values.hidden();
}

/// Spring's `SQL […]` and `bad SQL grammar […]`, and Hibernate's `[ERROR: …] [select …]`.
String _hideInBrackets(String text) {
  final values = _Values(text);
  for (var i = text.indexOf('['); i >= 0;) {
    var at = i + 1;
    final opens =
        _endsWith(text, 'SQL grammar ', i) ||
        (_endsWith(text, 'SQL ', i) && !_endsWith(text, 'executing SQL ', i)) ||
        (_endsWith(text, '] ', i) && values.isStatement(at));
    if (opens) at = values.read(at, text.length, unclosed: values.lastBracket, inBracket: true);
    i = text.indexOf('[', at);
  }
  return values.hidden();
}

const _dash = ' - ';
// the first line of the stack, or another one: what the driver said ends before it
final _frame = RegExp(r'(?:\n|\\n)\s{1,20}at ');
final _firstWord = RegExp(
  r'(?:insert|replace|merge|update|delete|with|call|create|alter|select)(?=\s|\\[nrt])',
  caseSensitive: false,
);

/// knex's `insert into … values ('ana') - duplicate key …`, anywhere in the text.
String _hideBeforeDash(String text) {
  final values = _Values(text);
  var near = _nextNear(text, 0);
  var first = _match(_firstWord, text, 0)?.start ?? text.length;
  for (var at = 0; at < text.length;) {
    final end = _match(_frame, text, at)?.start ?? text.length;
    final next = end + 1;
    final dash = end - _dash.length < at ? -1 : text.lastIndexOf(_dash, end - _dash.length);
    if (dash < at) {
      at = next;
      continue;
    }
    if (near != null && near.start < at) near = _nextNear(text, at);
    // with the database's word that it is a statement, its first word is enough, or the wrong one
    final isSure = near != null && near.start <= dash;
    var start = isSure ? _wrongWord(text, near.word, at, near.start) ?? dash : dash;
    if (first < at) first = _match(_firstWord, text, at)?.start ?? text.length;
    while (first < start) {
      if (_startsWord(text, first) && (isSure || values.isStatement(first, dash))) {
        start = first;
      } else {
        first = _match(_firstWord, text, first + 1)?.start ?? text.length;
      }
    }
    at = start == dash
        ? next
        : max(next, values.read(start, dash, unclosed: (from) => from <= dash ? dash : text.length));
  }
  return values.hidden();
}

/// The next ` - ` with ` near "word` after it, on the same line and with no quote between them: a database that did not
/// understand the statement repeats it from the word that is wrong. Each piece between two quotes is read once.
({int start, String word})? _nextNear(String text, int from) {
  var dash = _indexOf(text, _dash, from);
  while (dash < text.length) {
    final end = _nearStop.find(text, dash);
    if (end == text.length) return null;
    final near = (text.codeUnitAt(end - 1) == _backslash ? end - 1 : end) - ' near '.length;
    if (near > dash && text.codeUnitAt(end) != 0x0A && text.startsWith(' near ', near)) {
      dash = _indexOf(text, _dash, max(dash, near - 250));
      if (dash + 2 <= near) return (start: dash, word: _letters.matchAsPrefix(text, end + 1)![0]!);
    }
    dash = _indexOf(text, _dash, end);
  }
  return null;
}

final _letters = RegExp('[A-Za-z_]{0,100}');

/// The first place [word] is a whole word, from [from] to [to].
int? _wrongWord(String text, String word, int from, int to) {
  if (word.isEmpty) return null;
  for (var at = _indexOf(text, word, from); at + word.length <= to; at = _indexOf(text, word, at + 1)) {
    final end = at + word.length;
    // what comes after the last one is the ` - `
    if (_startsWord(text, at) && (end == to || !_inValue.has(text.codeUnitAt(end)))) return at;
  }
  return null;
}

/// Whether what comes before [at] is not of the same word. The `n` of a `\n` is not.
bool _startsWord(String text, int at) =>
    at == 0 ||
    !_inValue.has(text.codeUnitAt(at - 1)) ||
    _endsWith(text, r'\n', at) ||
    _endsWith(text, r'\r', at) ||
    _endsWith(text, r'\t', at);

// ----- what starts one -----

// a space, or one written out
const _space = r'(?:\s|\\[nrt])';
const _gap = '$_space{1,20}';
const _maybe = '$_space{0,20}';
// `"public"."full name"`, users, `shop`.`users`, [users]
const _table = r'(?:"[^"\n]{1,100}"|`[^`\n]{1,100}`|\[[^\]\n]{1,100}\]|[^\s"`(\[]){1,300}';
const _alias =
    '(?:$_gap(?:as$_gap)?'
    r'\w{1,60})?';

/// The beginning of a statement. The first word is not enough: "select a plan" and "update the app" are not one.
final _statement = RegExp(
  '$_maybe(?:'
  '(?:insert(?:$_gap\\w{1,20}){0,3}|replace)${_gap}into$_gap$_table$_maybe'
  r'(?:\(|(?:as|values|select|with|default|set|overriding)\b)|'
  'merge${_gap}into$_gap$_table$_alias${_gap}using\\b|'
  'delete${_gap}from$_gap$_table$_alias$_gap(?:where|using|order|limit|returning)\\b|'
  'with$_gap(?:recursive$_gap)?$_table$_maybe(?:\\([^()]{1,1000}\\)$_maybe)?as$_maybe'
  '(?:(?:not$_gap)?materialized$_maybe)?\\(|'
  'call$_gap[\\w.]{1,300}\\(|'
  '(select)(?=$_space))',
  caseSensitive: false,
);

// These two have an end that may be far, and it is looked for once in the text: without it, a text with the same
// beginning thousands of times would be read again from each one.
const _set = '${_gap}set$_gap[^\\s=]{1,300}$_maybe=';
const _password = r'(?:password|identified)\b';
final _farther = [
  for (final (start, end) in [('update$_gap', _set), ('(?:create|alter)$_gap(?:user|role)$_gap', _password)])
    (
      RegExp('$_maybe$start', caseSensitive: false),
      RegExp('$_maybe$start[^\\n]{1,300}?$end', caseSensitive: false),
      RegExp(end, caseSensitive: false),
    ),
];

/// How far that end is from where it starts, at most: the characters in between and the spaces, written out.
const _far = 500;

/// What a `select` starts with when it reads from no table: a literal, a function or an operation.
final _selected = RegExp(
  '$_gap(?:'
  r'''\\?['"$]|'''
  '\\($_maybe(?:[\'"\\d(]|select\\b)|'
  '\\d[\\w.]{0,300}(?:$_maybe(?:[,)]|::)|$_gap(?:as\\b|[-+*/%]$_gap[\'"\\d]))|'
  '[\\w.]{1,300}(?:$_maybe(?:[,(=<>|]|!=|::)|$_gap[+*/%~]$_gap))',
  caseSensitive: false,
);
final _from = RegExp('${_space}from$_gap["`\\[(\\\\A-Za-z_\u0080-\uffff]', caseSensitive: false);

// ----- its values -----

const _single = 0x27;
const _double = 0x22;
const _backslash = 0x5C;

/// The pieces of a statement: what opens a value, a placeholder, a number, and the words, whose digits stay.
final _piece = RegExp(
  r'''['"\[\]]|\\[nrt]|\$(?:[A-Za-z_\u0080-\uffff][\w\u0080-\uffff]*)?\$|[$?:]\d+|#?\.?\d|'''
  r'[A-Za-z_$@#\u0080-\uffff][\w$@#\u0080-\uffff]*(?:\.\d\w*)?',
);
final _exponent = RegExp(r'[+-]\d+');
final _notInNumber = _Chars('', others: true)..except('$_alphanumeric.');

/// A digit, or the dot before one.
bool _isNumber(int c) => (c >= 0x30 && c <= 0x39) || c == 0x2E;

/// The text with the values found in its statements hidden, in order.
class _Values {
  _Values(this.text);

  final String text;
  final _out = StringBuffer();
  var _done = 0;
  final _found = <RegExp, int>{};

  String hidden() => _done == 0 ? text : '$_out${text.substring(_done)}';

  void _cover(int from, int to) {
    _out
      ..write(text.substring(_done, from))
      ..write(redacted);
    _done = to;
  }

  /// Whether a statement starts at [at]. The table of a `select` comes [before] what follows the statement.
  bool isStatement(int at, [int? before]) {
    final found = _statement.matchAsPrefix(text, at);
    if (found == null) {
      return _farther.any((it) {
        final start = it.$1.matchAsPrefix(text, at);
        return start != null && _next(it.$3, at) < start.end + _far && it.$2.matchAsPrefix(text, at) != null;
      });
    }
    if (found[1] == null) return true;
    return _selected.matchAsPrefix(text, found.end) != null || _next(_from, found.end) < (before ?? text.length);
  }

  /// Where [pattern] is from [from] on, or the end of the text: one already found further on is not looked for again.
  int _next(RegExp pattern, int from) {
    final last = _found[pattern] ?? -1;
    return last >= from ? last : _found[pattern] = _match(pattern, text, from)?.start ?? text.length;
  }

  /// Hides the values that start before [to], or before the bracket that closes, and returns where it stopped: the
  /// last may end after it. [unclosed] says where a value that never closes ends.
  int read(int from, int to, {int Function(int from)? unclosed, bool inBracket = false}) {
    int last(int start) => unclosed == null ? text.length : unclosed(start);
    var depth = 1;
    for (var m = _match(_piece, text, from); m != null && m.start < to;) {
      final at = m.start;
      var end = m.end;
      switch (text.codeUnitAt(at)) {
        case 0x5B:
          depth++;
        case 0x5D:
          depth--;
          if (depth == 0 && inBracket) return end;
        case _single || _double:
          end = _readQuoted(at, last);
        // `$$ana$$`, `$tag$ana$tag$`
        case 0x24 when text.codeUnitAt(end - 1) == 0x24:
          if (end - at > 1) {
            final close = _indexOf(text, m[0]!, end);
            end = close == text.length ? last(end) : close + end - at;
            _cover(at, end);
          }
        // `a[1:3]`
        case 0x3A when at > from && _inValue.has(text.codeUnitAt(at - 1)):
          end = _numberEnd(at + 1);
          _cover(at + 1, end);
        case final c when _isNumber(c) || (c == 0x23 && end > at + 1 && _isNumber(text.codeUnitAt(at + 1))):
          final start = c == 0x23 ? at + 1 : at;
          end = _numberEnd(start);
          _cover(start, end);
      }
      m = _match(_piece, text, end);
    }
    return max(to, _done);
  }

  /// `1.5`, `0xFF`, `1e-5`.
  int _numberEnd(int at) {
    final end = _notInNumber.find(text, at);
    if (text.codeUnitAt(end - 1) | 0x20 != 0x65 || text.startsWith('0x', at) || text.startsWith('0X', at)) return end;
    return _exponent.matchAsPrefix(text, end)?.end ?? end;
  }

  /// The value of the quote at [open]. Returns what comes after it.
  int _readQuoted(int open, int Function(int from) unclosed) {
    final from = open + 1;
    final quote = text.codeUnitAt(open);
    var end = quote == _single ? _singleEnd(from) : _indexOf(text, _endsWith(text, r'\', open) ? r'\"' : '"', from);
    if (end == text.length) {
      // the quote that ends a text inside another, with nothing after it, opens no value
      if (_inValue.find(text, from) == end) return end;
      end = unclosed(from);
    }
    if (end > from && (quote == _single || !_isName(from, end))) _cover(from, end);
    if (text.startsWith(r'\"', end)) end++;
    return end < text.length && text.codeUnitAt(end) == quote ? end + 1 : end;
  }

  bool _isName(int from, int to) => to - from <= maxName && nameText.hasMatch(text.substring(from, to));

  /// `''` and `\'` are part of the value, and so is the quote of `'O'Brien'`, which nobody escaped.
  int _singleEnd(int from) {
    var at = _valueStop.find(text, from);
    while (at < text.length) {
      final next = at + 1 < text.length ? text.codeUnitAt(at + 1) : 0;
      if (text.codeUnitAt(at) == _backslash || next == _single) {
        at += 2;
      } else if (_inValue.has(next)) {
        at++;
      } else {
        return at;
      }
      at = _valueStop.find(text, at);
    }
    return text.length;
  }

  /// For a quote that never closes: the statement goes up to the last bracket, and what the database said stays.
  int lastBracket(int from) {
    // in a text that was cut, the bracket may be the value's
    if (text.endsWith('…')) return text.length;
    var at = text.lastIndexOf(']; ');
    if (at < from) at = text.lastIndexOf(']');
    final isHidden = text.startsWith(redacted, from) && at == from + redacted.length - 1;
    return at < from || isHidden ? text.length : at;
  }
}

/// Whether the character at [at] is not of the word before it: of a value, a quote right before one closes nothing.
bool closes(String text, int at) => at + 1 >= text.length || !_inValue.has(text.codeUnitAt(at + 1));

/// The first match from [from] on.
Match? _match(RegExp pattern, String text, int from) =>
    from > text.length ? null : pattern.allMatches(text, from).firstOrNull;

// ----- the search -----

/// Characters to look for, any of them. An expression costs many times more, and each value asks several times.
class _Chars {
  _Chars(String chars, {this.others = false}) {
    for (final c in chars.codeUnits) {
      _has[c] = true;
    }
  }

  /// The characters outside ASCII too.
  final bool others;
  final _has = List.filled(128, false);

  bool has(int c) => c < 128 ? _has[c] : others;

  /// Any but [chars].
  void except(String chars) {
    _has.fillRange(0, 128, true);
    for (final c in chars.codeUnits) {
      _has[c] = false;
    }
  }

  /// The first one from [from] on, or the end of the text.
  int find(String text, int from) {
    var at = from;
    while (at < text.length && !has(text.codeUnitAt(at))) {
      at++;
    }
    return min(at, text.length);
  }
}

final _valueStop = _Chars('\'\\');
final _nearStop = _Chars('\'"\n');

/// What a quote is part of the value before.
final _inValue = _Chars(_alphanumeric, others: true);
const _alphanumeric = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_';

/// Where [mark] is from [from] on, or the end of the text.
int _indexOf(String text, String mark, int from) {
  final at = from > text.length ? -1 : text.indexOf(mark, from);
  return at < 0 ? text.length : at;
}

/// Whether the text up to [end] ends with [mark].
bool _endsWith(String text, String mark, int end) => end >= mark.length && text.startsWith(mark, end - mark.length);
