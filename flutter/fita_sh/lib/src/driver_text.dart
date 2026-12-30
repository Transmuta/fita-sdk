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

import 'edits.dart';
import 'object_text.dart' show endOfValue, isSpace;
import 'plugin_log.dart';
import 'query_log.dart';
import 'redact.dart' show redacted;
import 'statement_text.dart';

/// What else is known of a text besides what is written in it: that the error is of MySQL or MariaDB, and that the logger
/// is the one of an ORM's queries, or GORM's fields.
typedef Known = ({bool mysql, bool query, bool gorm});

/// Nothing else is known.
const nothingKnown = (mysql: false, query: false, gorm: false);

/// The text says that the database is MySQL or MariaDB, where what is between double quotes is a text.
final _mysql = RegExp(
  r'error in your SQL syntax|my_?sql|mariadb|\berror \d{4} \(\w{5}\)|\bSQLSTATE\[\w{5}\]: [^\n:]{1,100}: [1-9]\d{3} |'
  r"\bSQLSTATE\[42S\d\d\]|\bER_[A-Z]{2,30}_|\bUnknown column '|\bDuplicate entry '",
  caseSensitive: false,
);

/// It is SQL Server or Oracle, whatever else it says.
final _another = RegExp(r'\[Microsoft\]|\bORA-\d');

/// The [text] without the passwords and the values a driver wrote in it.
String hideDriverText(String text, [Known known = nothingKnown]) {
  if (known.query) {
    // a text that is only a row goes first: a value in it could be taken for the start of a query
    final row = hideQueryRow(text);
    if (row != text) return row;
  }
  final out = _hideKnown(text.contains('://') ? hidePasswords(text) : text, known);
  return known.query ? hideOpening(out) : out;
}

/// What comes first is what the text is, and the rules read it in that order. But where a statement ends is not always
/// certain: a value may have a quote nobody escaped, or a database's error in it, and a text may be many logs, one after
/// the other. So each rule also reads, alone, the text as it came, and what any of the readings hides is hidden.
String _hideKnown(String text, Known known) {
  // a first word with a space after it is one of what `_isPlain` looks for, but not with one written out (`do\n`)
  if (_isPlain(text, known) && !text.contains(r'\')) return text;
  final inOrder = _hideInOrder(text, known);
  // most texts have neither a value nor a statement, and are read once
  if (inOrder == text && !text.contains(firstWord)) return text;
  final isJoined = inOrder != text;
  return hideAny(text, (it) {
    // sqflite writes its values with no quotes, and one in them would open a value where there is none
    final read = blankHidden(it, hidePluginLog(it) ?? it);
    final mysql = _isMysql(it, known);
    final sentences = _hideSentences(read);
    // a value in a sentence may have `params: [` in it, which takes what is after it, a query with values too
    final told = blankHidden(read, sentences);
    // in standard SQL a backslash escapes nothing: the quote after it closes the value
    final standard = read.replaceAll(r"\'", "x'");
    return [
      (text: it, left: it == text ? inOrder : _hideInOrder(it, known)),
      (text: read, left: sentences),
      (text: read, left: hideQueryLog(read, isQuery: known.query, mysql: mysql, gorm: known.gorm, onlyLeads: true)),
      ..._statementReadings(read, known, mysql: mysql, isJoined: isJoined),
      if (told != read) (text: told, left: _hideInOrder(told, known)),
      if (standard != read) ...[
        (text: standard, left: _hideInOrder(standard, known)),
        ..._statementReadings(standard, known, mysql: mysql, isJoined: isJoined),
      ],
    ];
  });
}

/// The readings that look for a statement, but the one of all the rules in order.
Iterable<Reading> _statementReadings(String text, Known known, {required bool mysql, required bool isJoined}) sync* {
  yield (text: text, left: hideStatements(text, mysql: mysql));
  yield (text: text, left: hideBeforeError(text, mysql: mysql, toLast: true));
  yield (text: text, left: hideEachStatement(text, mysql: mysql, gorm: known.gorm, isJoined: isJoined));
  // as though the statements with more words before the table were not any: what follows them may be read otherwise
  final plainer = blankWords(text);
  if (plainer != text) yield (text: plainer, left: _hideInOrder(plainer, known));
}

/// Whether there is nothing to look for: most texts have none of these characters, and what they do not have to say, a
/// statement before a dash, and the one Java's driver repeats.
bool _isPlain(String text, Known known) =>
    !_sign.hasMatch(text) && !_unsigned.any(text.contains) && !known.query && !mayBeQueryLog(text);

bool _isMysql(String text, Known known) => known.mysql || (_mysql.hasMatch(text) && !_another.hasMatch(text));

String _hideInOrder(String text, Known known) {
  if (!known.query) return _hideOnce(text, known);
  // knowing the logger never hides less: its rules read what is left of the text after all the others
  return _hideOnce(_hideOnce(text, (mysql: known.mysql, query: false, gorm: known.gorm)), known);
}

String _hideOnce(String text, Known known) {
  var out = text;
  if (_isPlain(out, known)) return out;
  final mysql = _isMysql(out, known);
  // it writes the values with no quotes, and one of them may open what is not a statement
  final plugin = hidePluginLog(out);
  out = plugin ?? out;
  void hideQueries([Sentences? sentences]) {
    // before anything reads the statement in it as one of a sentence
    out = hideQueryFields(out, mysql: mysql, sentences: sentences);
    out = hideStatements(out, mysql: mysql, sentences: sentences);
    if (plugin == null) {
      out = hideQueryLog(out, isQuery: known.query, mysql: mysql, gorm: known.gorm, sentences: sentences);
    }
  }

  // What comes first is what the text is: a query in the value of a sentence is not one, nor a sentence in the value of
  // a query. So a query after a sentence waits for the sentences before it.
  var rest = 0;
  hideQueries((of) {
    _NextSentence? next;
    return (from, to) {
      final isAfter = (next ??= _NextSentence(of))(from) < to;
      if (isAfter) rest = max(rest, of.length - to);
      return isAfter;
    };
  });
  if (rest > 0) {
    out = _hideSentences(out, rest);
    hideQueries();
  }
  out = _hideSentences(_hideStatement(out));
  if (out.contains(_plugin)) out = _hideDetails(out);
  return out.contains(_break) ? _hideLines(out) : out;
}

/// The sentences with which a driver repeats a value: the ones that start before the last [rest] characters.
String _hideSentences(String text, [int rest = 0]) {
  var out = text;
  if (_consideredNames.any(out.contains)) out = _hideConsidered(out, rest);
  if (out.contains(_notAddress)) out = _hideNotAddress(out, rest);
  final signs = {
    for (final sign in _signs)
      if (out.contains(sign)) sign,
  };
  for (final sentence in _sentences) {
    if (signs.contains(sentence.sign) && out.contains(sentence.start)) {
      out = _hideSentence(out, sentence, out.length - rest);
    }
  }
  return out;
}

const _consideredNames = ['failingDocumentId', 'consideredValue'];
const _notAddress = ' does not appear to be an IPv4 or IPv6 ';
const _unsigned = [' - ', ' in SQL ', 'unable to encode ', _notAddress, ..._consideredNames];

/// Where the next sentence of a text starts, from a place on, which only goes forward.
class _NextSentence {
  _NextSentence(this.text);

  static final _all = {for (final sentence in _sentences) sentence.start, ..._consideredNames};

  final String text;
  late final _seek = Seeker(text);
  late final _starts = _all.where(text.contains).toList();
  late final _address = text.indexOf(_notAddress);

  /// Python's, whose value comes before it: from the start of its line.
  late final _line = _address < 0 ? text.length : text.lastIndexOf('\n', _address) + 1;
  var _next = -1;

  int call(int at) {
    if (_next < at) {
      _next = _starts.map((start) => _seek(start, at)).fold(_line < at ? text.length : _line, min);
    }
    return _next;
  }
}

final _quotedValue = RegExp('(?:^|[^\\w])b?([\'"])');
final _digit = RegExp(r'\d');

/// Python's `'ana' does not appear to be an IPv4 or IPv6 interface`, where the value comes before the sentence.
String _hideNotAddress(String text, int rest) {
  var at = 0;
  return _hide(text, (from) {
    for (var i = text.indexOf(_notAddress, at); i >= 0; i = text.indexOf(_notAddress, at)) {
      final line = max(from, max(at, lastIn(text, '\n', at, i) + 1));
      at = i + _notAddress.length;
      // asyncpg's, whose sentence has the value twice
      if (text.substring(line, i).contains(r'invalid input for query argument $')) continue;
      var start = i;
      while (start > line && _digit.hasMatch(text[start - 1])) {
        start--;
      }
      if (start < i) return (start, i);
      // the first quote of the line that opens a value: this one may have others inside
      final base = max(0, line - 1);
      for (final m in _quotedValue.allMatches(text.substring(base, i))) {
        start = base + m.end;
        if (rest > 0 && start > text.length - rest) break;
        if (m[1] == text[i - 1] && start < i - 1) return (start, i - 1);
      }
    }
    return null;
  });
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

/// The search in the text of a sentence, which asks for its columns and its lines too.
class _Seeker extends Seeker {
  _Seeker(super.text);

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

  bool has(int c) => c < 128 ? _has[c] : _isOther || (spaces && isSpace(c));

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
String hidePasswords(String text) {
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

/// The same, where the value is written with its line breaks as `\n`, and only a real one ends the line.
int _toLastWritten(String mark, String text, int from, _Seeker seek) {
  final at = lastIn(text, mark, from, seek('\n', from));
  return at < 0 ? text.length : at;
}

/// The value goes up to the last ` (` of the line, which says what is wrong with it, and may repeat the value.
int _toReason(String text, int from, _Seeker seek) {
  final at = lastIn(text, _notAddress, from, seek('\n', from));
  return at < 0 ? _toLastWritten(' (', text, from, seek) : at;
}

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
int _toLastParenthesis(String text, int from, _Seeker seek) => _toLastOf(')', text, from);
int _toLastBracket(String text, int from, _Seeker seek) => _toLastOf(']', text, from);

int _toLastOf(String mark, String text, int from) {
  final at = text.lastIndexOf(mark);
  return at >= from ? at : text.length;
}

/// The bracket right before what only knex writes next.
int? _toKnexUid(String text, int from, _Seeker seek) {
  final uid = seek('__knexQueryUid', from);
  // with none between the two, looking back for each one would read the text again
  return uid < text.length && seek(']', from) < uid ? text.lastIndexOf(']', uid) : null;
}

/// The last end mark of the line, because a value may have one, or the first one further on. With none the text was cut,
/// and it goes to the end, unless EF Core hid the values itself: `@p='?'`.
int? _toCommandType(String text, int from, _Seeker seek) {
  const mark = "], CommandType='";
  final next = seek(mark, from);
  if (next < text.length) return max(next, lastIn(text, mark, from, seek('\n', from)));
  return _noValues.matchAsPrefix(text, from) != null ? null : text.length;
}

final _noValues = RegExp(r"(?:@?\w{1,100}='\?'(?: \([^()]{0,100}\))*(?:, )?){1,300}\]");
const _formats = [' into binary format for ', ' into text format for '];

/// The value goes up to the last ` into text format for ` of the line.
int? _toFormat(String text, int from, _Seeker seek) {
  final end = seek('\n', from);
  if (_formats.map((mark) => seek(mark, from)).reduce(min) >= end) return null;
  return _formats.map((mark) => lastIn(text, mark, from, end)).reduce(max);
}

/// The same with a quote, or up to the one that closes that piece of the error.
int _toLastQuote(String text, int from, _Seeker seek) =>
    from + find(_quoteEnd, text.substring(from, seek.lastOfLine('"', from)), 0);

final _keyEnd = _upTo([') already exists', ') is not present in', ') is still referenced', ') conflicts with']);

// The names the Dart client of Postgres writes after each piece of an error, all on the same line. None opens with a quote.
const _next = ' (?:detail|hint|table|column|constraint|position|where):(?! ")';
final _rowEnd = RegExp('\\)\\.?(?=\$|[\n"\'\\\\\\]]|$_next)');
final _quoteEnd = RegExp('"(?=$_next|, SQL logic error)');
// the quote that closes a piece of the query: the value can have quotes of its own
final _nearEnd = RegExp(r'''"(?=$|[\s\u0085\\),.:;'\]}])''');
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

const _signs = ['"', "'", '`', '(', '{', '[', 'p', 'S', ':', r'$', 'u'];

final _sentences = [
  // Postgres, in any language of the server: `Key (email)=(ana@example.com) already exists.`
  _Sentence(')=(', (text, from, seek) {
    if (!seek.hasColumns(from - 3)) return null;
    return _keyEnd(text, from, seek) ?? seek.lastOfLine(')', from);
  }),
  _Sentence('Failing row contains (', (text, from, seek) => find(_rowEnd, text, from)),
  _Sentence('invalid input syntax for ', then: ': ', quote: '"', _toLastQuote),
  _Sentence('invalid input value for ', then: ': ', quote: '"', _toLastQuote),
  _Sentence('malformed array literal: ', quote: '"', _toLastQuote),
  _Sentence('malformed record literal: ', quote: '"', _toLastQuote),
  _Sentence('field value out of range: ', quote: '"', _toLastQuote),
  _Sentence('value ', quote: '"', _upTo(['" is out of range', r'\" is out of range'])),
  _Sentence(' at or near ', quote: '"', _unless(_word, (text, from, seek) => find(_nearEnd, text, from + 1))),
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
  _Sentence('[parameters: ', (text, from, seek) => _toLastWritten(']', text, from, seek)),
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
  // a number that does not fit, with the expression around it, in MySQL
  _Sentence.quoted(' value is out of range in ', "'"),
  // what Postgres says of a JSON, without the label of its line
  _Sentence('Token ', quote: '"', _upTo(['" is invalid', r'\" is invalid'])),
  for (final what in const [
    'end of input',
    'array element or "]"',
    '"," or "]"',
    '":"',
    'JSON value',
    'string',
    'string or "}"',
    '"," or "}"',
  ])
    _Sentence.quoted('Expected $what, but found ', '"'),
  _Sentence('JSON data, line ', then: ': ', _toLineEnd),
  // asyncpg, which cuts the value: `$1: 'ana' ('str' object cannot be interpreted as an integer)`
  _Sentence(r'invalid input for query argument $', then: ': ', _toReason),
  // pgx, which writes any value of Go there
  _Sentence('unable to encode ', sign: 'u', _toFormat),
  _Sentence.quoted('invalid UUID ', "'"),
  _Sentence.quoted('invalid UUID ', '"'),
  // a piece of the statement, in a database that says nothing after it
  _Sentence('near ', quote: '"', (text, from, seek) {
    final to = seek(_nearEnd, from);
    return seek("'", from) < to ? to : null;
  }),
  // MongoDB, the query it could not run
  _Sentence('error processing query: ', then: 'Tree: ', within: _code, (text, from, seek) {
    return ['\nSort: ', r'\nSort: ', ' planner returned error'].map((mark) => seek(mark, from)).reduce(min);
  }),
  // Hibernate's parameters, and what it read
  _Sentence('binding parameter ', then: '- [', _toLastBracket),
  _Sentence('extracted value ', then: '-> [', _toLastBracket),
  _Sentence('extracted value ', then: '- [', _toLastBracket),
  // EF Core's
  _Sentence('[Parameters=[', _toCommandType),
  // TypeORM's and Drizzle's, when the query is in a text of its own
  _Sentence('-- PARAMETERS: [', _toLast(']')),
  _Sentence('-- params: [', _toLast(']')),
  // knex's
  _Sentence('bindings: [', _toKnexUid),
  _Sentence('bindings":[', _toKnexUid),
  _Sentence(r'bindings\":[', _toKnexUid),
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

// what MongoDB puts in `errInfo` when a document does not pass the collection's validation
final _considered = RegExp(
  r'''(?:failingDocumentId|consideredValues?)(?:\\*["'])?[\s\u0085]{0,20}(?:=>|[:=])[\s\u0085]{0,20}''',
);

String _hideConsidered(String text, int rest) => _hide(text, (from) {
  for (final found in _considered.allMatches(text, from)) {
    if (found.end > text.length - rest) return null;
    final end = endOfValue(text, found.end);
    if (end > found.end) return (found.end, end);
  }
  return null;
});

String _hideSentence(String text, _Sentence sentence, int limit) {
  final seek = _Seeker(text);
  var at = 0;
  return _hide(text, (from) {
    at = max(at, from);
    for (var i = text.indexOf(sentence.start, at); i >= 0 && i < limit; i = text.indexOf(sentence.start, at)) {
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
  r'(?:LINE|LINHA|L[IÍ]NEA) (?:\d{1,9}|\[redacted\]): )',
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
      return (at, find(_afterLine, text, at));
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
