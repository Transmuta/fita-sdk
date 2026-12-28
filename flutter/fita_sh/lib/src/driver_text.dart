// What a driver or a plugin writes in a text and never leaves the app (`contract/driver_text.json`): the password in a
// connection address (`postgres://shop:test@db/shop`), and the values of the row a database quotes in its error
// (`Key (email)=(…) already exists.`). An app that writes `'failed: $e'` in a log sends the same text, so it is looked
// for in every text, and no option lets it through. What says where it broke stays: the user and the host, the
// constraint, the table and the columns.
//
// Beyond the contract, what an app in Dart has: sqflite puts the SQL and its arguments after the message, sqlite3
// (and drift over it) the statement and its parameters, Android the statement it could not compile, and a
// PlatformException its `details`, which may hold anything. The error's code goes apart (`error_details.dart`).
//
// Only searches that move forward, without going back: the text comes from outside.

import 'dart:math';

import 'redact.dart' show redacted;
import 'statement_text.dart';

/// The [text] without the passwords and the values a driver wrote in it.
String hideDriverText(String text) {
  var out = text;
  if (out.contains('://')) out = _hidePasswords(out);
  // most texts have none of these characters, and what they do not have to say: a statement before a dash, and the one
  // Java's driver repeats
  if (!_sign.hasMatch(out) && !out.contains(' - ') && !out.contains(' in SQL ')) return out;
  // what is hidden never makes a new sentence, and may leave the text much longer: what it has is asked to this one
  final before = out;
  out = _hideStatement(hideStatements(out));
  final signs = {
    for (final sign in _signs)
      if (before.contains(sign)) sign,
  };
  for (final sentence in _sentences) {
    if (signs.contains(sentence.sign) && before.contains(sentence.start)) out = _hideSentence(out, sentence);
  }
  if (out.contains(_plugin)) out = _hideDetails(out);
  return before.contains(_break) ? _hideLines(out) : out;
}

final _sign = RegExp('["\'({\\[\n:`\$]');

/// A line break, which a text that quotes another may have as `\n`.
final _break = RegExp(r'\n|\\n');

/// The [text] with what is in each span hidden. [next] gives them in order, or `null` at the end.
String _hide(String text, (int, int)? Function(int from) next) {
  final out = StringBuffer();
  var done = 0;
  for (var span = next(0); span != null; span = next(done)) {
    out
      ..write(text.substring(done, span.$1))
      ..write(redacted);
    done = span.$2;
  }
  return done == 0 ? text : (out..write(text.substring(done))).toString();
}

/// Where the marks are in one text. The search only goes forward: a mark already found further on, or that is in no
/// other place, is not looked for again. Without this, a text with the same beginning thousands of times would be
/// read to the end each time.
class _Seeker {
  _Seeker(this.text);

  final String text;
  final _found = <String, int>{};

  /// Where [mark] is from [from] on, or the end of the text.
  int call(String mark, int from) {
    var at = _found[mark] ?? -1;
    if (at < from) {
      at = from > text.length ? -1 : text.indexOf(mark, from);
      if (at < 0) at = text.length;
      _found[mark] = at;
    }
    return at;
  }

  int? _open;
  var _read = 0;

  /// Whether a list of columns ends at [close], on the same line and with a space before it: a formula, `f(x)=(a+b)`,
  /// has none. What is between two of them is read once.
  bool hasColumns(int close) {
    for (var at = close - 1; at >= _read; at--) {
      final c = text.codeUnitAt(at);
      if (c == 0x0A || (c == 0x28 && at > 0 && text.codeUnitAt(at - 1) == 0x20)) {
        _open = c == 0x0A ? null : at;
        break;
      }
    }
    _read = close;
    return _open != null && close - _open! < _columns;
  }

  /// Where the line of [from] ends.
  int lineEnd(int from) => min(this('\n', from), this(r'\n', from));

  /// The last [mark] of the line, or the end of the text: a value may have a line break in it.
  int lastOfLine(String mark, int from) {
    final end = lineEnd(from) - 1;
    final at = end < from ? -1 : text.lastIndexOf(mark, end);
    return at >= from ? at : text.length;
  }
}

/// Where [pattern] is from [from] on, or the end of the text.
int _find(RegExp pattern, String text, int from) =>
    from > text.length ? text.length : pattern.allMatches(text, from).firstOrNull?.start ?? text.length;

// ----- the address -----

/// Characters to look for, any of them. An expression costs many times more, and an address asks several times.
class _Chars {
  _Chars(String chars, {this.spaces = true}) : _isOther = false {
    for (final c in chars.codeUnits) {
      _has[c] = true;
    }
  }

  /// Any but these.
  _Chars.others(String chars) : spaces = true, _isOther = true {
    _has.fillRange(0, 128, true);
    for (final c in chars.codeUnits) {
      _has[c] = false;
    }
  }

  /// The spaces outside ASCII too.
  final bool spaces;
  final _has = List.filled(128, false);

  /// All that is outside ASCII.
  final bool _isOther;

  bool has(int c) => c < 128 ? _has[c] : _isOther || (spaces && _isSpace(c));

  static bool _isSpace(int c) =>
      c == 0xA0 ||
      c == 0x1680 ||
      (c >= 0x2000 && c <= 0x200A) ||
      c == 0x2028 ||
      c == 0x2029 ||
      c == 0x202F ||
      c == 0x205F ||
      c == 0x3000 ||
      c == 0xFEFF;

  /// The first one from [from] on, or the end of the text.
  int find(String text, int from) {
    var at = from;
    while (at < text.length && !has(text.codeUnitAt(at))) {
      at++;
    }
    return at;
  }
}

// what ends an address in a text
const _stops = ' \t\n\v\f\r"\'`<>';
final _outside = _Chars(_stops);
final _userEnd = _Chars('$_stops/?#@:');
final _hostEnd = _Chars('$_stops/?#@');
final _portEnd = _Chars('$_stops/?#,;)]}');
final _notInSpaces = _Chars('\n"\'`<>@', spaces: false);

/// How far the `@` of a password with spaces is.
const _near = 100;

/// Only digits, or nothing, up to what ends a host.
bool _isPort(String text, int from) {
  var at = from;
  while (at < text.length && text.codeUnitAt(at) >= 0x30 && text.codeUnitAt(at) <= 0x39) {
    at++;
  }
  return at == text.length || _portEnd.has(text.codeUnitAt(at));
}

/// A password with a space in it, which only a wrong address has: up to the `@`, near and on the same line.
int? _withSpaces(String text, int from) {
  final end = min(from + _near, text.length - 1);
  for (var at = from; at <= end; at++) {
    final c = text.codeUnitAt(at);
    if (_notInSpaces.has(c)) return c == 0x40 && at > from ? at : null;
  }
  return null;
}

/// `scheme://user:password@host`: the password, which may have `/`, `:` and `@` in it when the app did not encode it.
String _hidePasswords(String text) {
  final seek = _Seeker(text);
  var at = 0;
  var end = 0;
  return _hide(text, (from) {
    at = max(at, from);
    for (var i = text.indexOf('://', at); i >= 0; i = text.indexOf('://', at)) {
      at = i + 3;
      final colon = _userEnd.find(text, at);
      // `[::1]` is a host, and what comes after a host is its port
      if (!text.startsWith(':', colon) || text.startsWith('[', at)) continue;
      final start = colon + 1;
      if (_isPort(text, start)) continue;
      if (end < start) end = _outside.find(text, start);
      var last = seek('@', start);
      if (last >= end) {
        final spaces = _withSpaces(text, start);
        if (spaces != null) return (start, at = spaces);
        // no other address starts in this one with a password
        at = end;
        continue;
      }
      var more = _hostEnd.find(text, last + 1);
      while (text.startsWith('@', more)) {
        last = more;
        more = _hostEnd.find(text, last + 1);
      }
      at = last;
      if (last > start) return (start, last);
    }
    return null;
  });
}

// ----- the row -----

/// Where the value that starts at `from` ends, or `null` when it is not one.
typedef _End = int? Function(String text, int from, _Seeker seek);

/// The value goes up to the first of [marks]. Without one, it is not a value.
_End _upTo(List<String> marks) => (text, from, seek) {
  final end = marks.map((mark) => seek(mark, from)).reduce(min);
  return end < text.length ? end : null;
};

/// The same, unless what is there is not a value ([isKept]): a word of SQL, the name of a column.
_End _unless(RegExp isKept, _End end) => (text, from, seek) {
  final to = end(text, from, seek);
  return to == null || (to - from <= maxName && isKept.hasMatch(text.substring(from, to))) ? null : to;
};

/// The value goes up to the last [mark] of the line.
_End _toLast(String mark) =>
    (text, from, seek) => seek.lastOfLine(mark, from);

int _toLineEnd(String text, int from, _Seeker seek) => seek.lineEnd(from);

/// The rest of the line, unless what is there, with no quotes around it, is a name and nothing else.
int? _unlessNamed(String text, int from, _Seeker seek) {
  final first = from < text.length ? text[from] : '';
  if (first == '"' || first == "'" || first == r'\') return null;
  final to = seek.lineEnd(from);
  final end = _notInName.find(text, from);
  return end >= to || (_afterName.contains(text[end]) && closes(text, end)) ? null : to;
}

final _notInName = _Chars.others('abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.\$ -');
const _afterName = '"\'\\)]},;:…';

/// The value goes up to the last parenthesis of the text.
int _toLastParenthesis(String text, int from, _Seeker seek) {
  final at = text.lastIndexOf(')');
  return at >= from ? at : text.length;
}

/// The same with a quote, or up to the one that closes that piece of the error.
int _toLastQuote(String text, int from, _Seeker seek) =>
    from + _find(_quoteEnd, text.substring(from, seek.lastOfLine('"', from)), 0);

final _keyEnd = _upTo([') already exists', ') is not present in', ') is still referenced', ') conflicts with']);

// The names the Dart client of Postgres writes after each piece of an error, all on the same line.
const _next = ' (?:detail|hint|table|column|constraint|position|where):';
final _rowEnd = RegExp('\\)\\.?(?=\$|[\n"\'\\\\\\]]|$_next)');
final _quoteEnd = RegExp('"(?=$_next|, SQL logic error)');
// the quote that closes a piece of the query: the value can have quotes of its own
final _nearEnd = RegExp(r'''"(?=$|[\s\\),.:;'\]}])''');
final _word = RegExp(r'''^(?:[A-Za-z_]+|[^\w'"]+)$''');

/// How far the columns of a key go: `Key (email)=(`.
const _columns = 1000;

/// How far the value is from the start of a sentence with something in between: `for type integer: "`.
const _type = 300;

/// The same for Prisma, which writes lines of the app's code there.
const _code = 2000;

/// A sentence of a database: what comes before the value, and where it ends.
class _Sentence {
  _Sentence(this.start, this.end, {this.then, this.within = _type, this.quote, String? sign}) : _sign = sign;

  /// `column "…" does not exist`: a name stays, and the value of who mixed up the quotes does not.
  _Sentence.missing(String what)
    : this('$what ', quote: '"', _unless(nameText, _upTo(['" does not exist', r'\" does not exist'])));

  /// The value goes from the quote after [start] to the last one of the line.
  _Sentence.quoted(String start, String quote, {String? then}) : this(start, then: then, quote: quote, _toLast(quote));

  final String start;

  /// After [start] comes something and then this: `for type integer: "`. At most [within] characters further on.
  final String? then;
  final int within;

  /// The quote that opens the value, which may have backslashes before it.
  final String? quote;
  final _End end;

  /// A character every text with this sentence has: looking for each start costs more.
  late final String sign = _sign ?? quote ?? _signs.firstWhere('$start$then'.contains);
  final String? _sign;
}

const _signs = ['"', "'", '`', '(', '{', '[', 'p', 'S', ':', r'$'];

final _sentences = [
  // Postgres, in any language of the server: `Key (email)=(ana@example.com) already exists.`
  _Sentence(')=(', (text, from, seek) {
    if (!seek.hasColumns(from - 3)) return null;
    return _keyEnd(text, from, seek) ?? seek.lastOfLine(')', from);
  }),
  _Sentence('Failing row contains (', (text, from, seek) => _find(_rowEnd, text, from)),
  _Sentence('invalid input syntax for ', then: ': ', quote: '"', _toLastQuote),
  _Sentence('invalid input value for ', then: ': ', quote: '"', _toLastQuote),
  _Sentence('malformed array literal: ', quote: '"', _toLastQuote),
  _Sentence('malformed record literal: ', quote: '"', _toLastQuote),
  _Sentence('field value out of range: ', quote: '"', _toLastQuote),
  _Sentence('value ', quote: '"', _upTo(['" is out of range', r'\" is out of range'])),
  _Sentence(' at or near ', quote: '"', _unless(_word, (text, from, seek) => _find(_nearEnd, text, from + 1))),
  _Sentence.missing('column'),
  // SQLite
  _Sentence('near ', quote: '"', _unless(_word, _upTo(['": syntax error', r'\": syntax error']))),
  _Sentence('unrecognized token: ', quote: '"', _toLastQuote),
  // MySQL and MariaDB
  _Sentence('Duplicate entry ', quote: "'", (text, from, seek) {
    // the end of the sentence may be in the value: it is the last one of the line
    final end = seek.lastOfLine("' for key", from);
    return end < text.length ? end : seek("' for key", from);
  }),
  _Sentence('Truncated incorrect ', then: ' value: ', quote: "'", _toLast("'")),
  _Sentence(' value: ', quote: "'", _upTo(["' for column", "' for function"])),
  _Sentence(' near ', quote: "'", _upTo(["' at line "])),
  // SQL Server
  _Sentence('The duplicate key value is (', (text, from, seek) => seek(').', from)),
  _Sentence('varchar value ', quote: "'", _upTo(["' to data type"])),
  _Sentence('Truncated value: ', quote: "'", _toLast("'")),
  // Oracle
  _Sentence('row with column values (', _toLast(')')),
  // MongoDB
  _Sentence('dup key: {', _toLast('}')),
  // what a library adds: the parameters
  _Sentence('\nparams: ', (text, from, seek) => text.length),
  _Sentence(r'\nparams: ', (text, from, seek) => text.length),
  _Sentence('[parameters: ', _toLast(']')),
  // Go, about an address it could not read
  _Sentence('invalid port ', quote: '"', _upTo(['" after host', r'\" after host'])),
  _Sentence('invalid URL escape ', quote: '"', _toLastQuote),
  // Postgres, a value that does not fit its format
  _Sentence('invalid value ', quote: '"', _upTo(['" for "', r'\" for \"'])),
  // Java's Postgres driver: a value of the wrong type, and the statement with a quote that never closes
  _Sentence('Bad value for type ', then: ' : ', _toLineEnd),
  _Sentence('Bad value for type timestamp/date/time: ', _toLineEnd),
  _Sentence(' started at position ', then: ' in SQL ', (text, from, seek) => seek('. Expected ', from)),
  // Laravel writes the values in the statement with no quotes: the whole of it goes
  _Sentence(' (Connection: ', then: ', SQL: ', _toLastParenthesis),
  _Sentence(' (SQL: ', _toLastParenthesis),
  // more of Postgres
  _Sentence.missing('role'),
  _Sentence.missing('database'),
  _Sentence.missing('relation'),
  _Sentence.quoted('invalid value for parameter ', '"', then: ': '),
  _Sentence.quoted(' in tsquery: ', '"'),
  _Sentence('time zone ', quote: '"', _upTo(['" not recognized', r'\" not recognized'])),
  // more of SQLite
  _Sentence('no such column: ', quote: '"', _unless(nameText, _upTo(['" - should this be', r'\" - should this be']))),
  _Sentence('no such column: ', _unlessNamed),
  _Sentence.quoted('bad JSON path: ', "'"),
  // more of MySQL
  _Sentence.quoted('XPATH syntax error: ', "'"),
  _Sentence.quoted(" can't be set to the value of ", "'"),
  _Sentence('Unknown column ', quote: "'", _unless(nameText, _upTo(["' in '"]))),
  _Sentence('Unknown database ', quote: "'", _unless(nameText, _toLast("'"))),
  // more of MongoDB
  _Sentence('Failed to parse ', then: ' ', quote: "'", _upTo([r"' in $convert"])),
  _Sentence('Error parsing date string ', quote: "'", _upTo(["'; "])),
  _Sentence.quoted('unrecognized time zone identifier: ', '"'),
  _Sentence(' with non-numeric argument: {', _toLast('}')),
  _Sentence(' of non-numeric type. {', _upTo(['} has the field '])),
  _Sentence('Cannot create field ', then: ' in element {', _toLast('}')),
  _Sentence('unknown operator: ', _unlessNamed),
  _Sentence('Unknown expression ', sign: r'$', _unlessNamed),
  _Sentence.quoted('no such command: ', "'"),
  // Redis, and its client for Python
  _Sentence('unknown command ', quote: "'", _upTo(["', with args beginning"])),
  _Sentence('unknown command ', quote: '`', _upTo(['`, with args beginning'])),
  _Sentence.quoted('with args beginning with: ', "'"),
  _Sentence.quoted('with args beginning with: ', '`'),
  _Sentence('unknown subcommand ', quote: "'", _upTo(["'. Try "])),
  _Sentence.quoted(' for CONFIG SET - ', "'"),
  _Sentence('Error in ACL SETUSER modifier ', quote: "'", _upTo(["': "])),
  _Sentence.quoted('user_script:', "'", then: ' near '),
  _Sentence('Command # ', then: ' (', _upTo([') of pipeline caused error'])),
  // Prisma: the object of the call, with the values in it, up to the blank line
  _Sentence('` invocation', then: '{\n', within: _code, (text, from, seek) => seek('\n\n', from)),
  _Sentence('` invocation', then: r'{\n', within: _code, (text, from, seek) => seek(r'\n\n', from)),
];

/// Where the value of [sentence] starts, when its start ends at [from], or `null` when there is none.
int? _open(String text, int from, _Sentence sentence, _Seeker seek) {
  var at = from;
  if (sentence.then case final then?) {
    at = seek(then, from) + then.length;
    // the second: there is none until the end of the text
    if (at - from > sentence.within || at > text.length) return null;
  }
  final quote = sentence.quote;
  if (quote == null) return at;
  while (text.startsWith(r'\', at)) {
    at++;
  }
  return text.startsWith(quote, at) ? at + 1 : null;
}

String _hideSentence(String text, _Sentence sentence) {
  final seek = _Seeker(text);
  var at = 0;
  return _hide(text, (from) {
    at = max(at, from);
    for (var i = text.indexOf(sentence.start, at); i >= 0; i = text.indexOf(sentence.start, at)) {
      at = i + sentence.start.length;
      final value = _open(text, at, sentence, seek);
      if (value == null) continue;
      final to = sentence.end(text, value, seek);
      if (to != null && to > value) return (value, to);
    }
    return null;
  });
}

// Postgres's lines, with the two spaces only it writes, in the languages of the server Fita's customers use
final _line = RegExp(
  r'(?:\n|\\n)(?:(?:DETAIL|DETALHE|DETALLE|CONTEXT|CONTEXTO|QUERY|CONSULTA|STATEMENT|COMANDO|SENTENCIA): {2}|'
  r'(?:LINE|LINHA|L[IÍ]NEA) \d{1,9}: )',
);
// what may come after one: another of its lines, a library's, or the stack
final _afterLine = RegExp(r'(?:\n|\\n)(?:[A-ZÇÃÉÍ]{4,12}(?: \d{1,9})?: |\[|\(|[ \t]+(?:at |\.\.\. )|Caused by: )');
final _hiddenAlready = RegExp(r'^\[redacted\]|(?:\)=\(|contains \()\[redacted\]');

String _hideLines(String text) {
  final seek = _Seeker(text);
  var at = 0;
  return _hide(text, (from) {
    at = max(at, from);
    for (final line in _line.allMatches(text, at)) {
      // the sentence stays when its value is already gone: it says the constraint's columns
      at = line.end;
      if (_hiddenAlready.hasMatch(text.substring(at, min(seek.lineEnd(at), at + 2 * _columns)))) continue;
      return (at, _find(_afterLine, text, at));
    }
    return null;
  });
}

// ----- the statement of sqflite, sqlite3 and Android -----

// what comes after each of these is the statement, with no end that can be told from the rest of the text
const _statements = [") sql '", ', while compiling: ', 'Causing statement: ', 'Causing statement (at position '];

String _hideStatement(String text) {
  var cut = -1;
  for (final mark in _statements) {
    final at = text.indexOf(mark);
    if (at >= 0 && (cut < 0 || at + mark.length < cut)) cut = at + mark.length;
  }
  return cut < 0 ? text : '${text.substring(0, cut)}$redacted';
}

// ----- a plugin's error -----

// `PlatformException(code, message, details, stack)`: with both empty, there is nothing to hide
const _plugin = 'PlatformException(';
const _emptyDetails = ', null, null';

// The message can have commas of its own, and is cut at the first one: what comes next may already be the details.
String _hideDetails(String text) {
  final code = text.indexOf(', ', text.indexOf(_plugin) + _plugin.length);
  final end = text.lastIndexOf(')');
  if (code < 0 || end < code || text.substring(code, end).endsWith(_emptyDetails)) return text;
  final message = text.indexOf(', ', code + 2);
  return message < 0 || message > end ? text : '${text.substring(0, message + 2)}$redacted${text.substring(end)}';
}
