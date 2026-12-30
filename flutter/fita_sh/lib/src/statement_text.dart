// The values the app wrote by hand in a statement that a library repeats in its error, or a log beside it
// (`statements_about`, in `contract/driver_text.json`): `[SQL: select … where email = '…']`. The statement stays and its
// values go. They are looked for only inside a statement, one kind of library at a time, and no search goes back. What
// logs one is in `query_log.dart`.

import 'dart:math';

import 'object_text.dart' show closingQuote, isSpace, wide;
import 'redact.dart' show redacted;

/// A name, and not the value of who mixed up the quotes.
final nameText = RegExp(r'^[\w.$ -]+$');

/// How long what may be a word or a name is, at most.
const maxName = 300;

/// Whether a sentence of a driver starts from a place of a text on and before another, where a query would start. That
/// query may be in the value the sentence repeats, which whoever fills in a form chooses, so the sentence is read first.
typedef IsAfterSentence = bool Function(int from, int to);

/// The one of a text.
typedef Sentences = IsAfterSentence Function(String text);

/// The [text] without the values in its statements. In [mysql], what is between double quotes is a text, and never a
/// name. With [sentences], it stops at the first statement that comes after one.
String hideStatements(String text, {bool mysql = false, Sentences? sentences}) {
  var out = text;
  for (final written in _written) {
    if (out.contains(written.$1)) out = _hideWritten(out, written.$1, written.$2, mysql, sentences);
  }
  if (out.contains(_dash) || (out.contains(': ') && out.contains(said))) {
    out = hideBeforeError(out, mysql: mysql, sentences: sentences);
  }
  return out.contains('[') ? _hideInBrackets(out, mysql, sentences) : out;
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

String _hideWritten(String text, String start, List<String> ends, bool mysql, Sentences? sentences) {
  final values = Values(text, mysql: mysql);
  final seek = Seeker(text);
  final isAfter = sentences?.call(text);
  var last = 0;
  for (var i = text.indexOf(start); i >= 0;) {
    if (isAfter != null && isAfter(last, i)) break;
    var at = i + start.length;
    // what SQLite did not understand may not even start as a statement
    if (ends.isNotEmpty || values.isStatement(at) || _endsWith(text, '": syntax error', i)) {
      at = values.read(at, ends.map((mark) => seek(mark, at)).fold(text.length, min));
    }
    last = at;
    i = text.indexOf(start, at);
  }
  return values.hidden();
}

/// Spring's `SQL […]` and `bad SQL grammar […]`, and Hibernate's `[ERROR: …] [select …]`.
String _hideInBrackets(String text, bool mysql, Sentences? sentences) {
  final values = Values(text, mysql: mysql);
  final isAfter = sentences?.call(text);
  var last = 0;
  for (var i = text.indexOf('['); i >= 0;) {
    var at = i + 1;
    final opens =
        _endsWith(text, 'SQL grammar ', i) ||
        (_endsWith(text, 'SQL ', i) && !_endsWith(text, 'executing SQL ', i)) ||
        (_endsWith(text, '] ', i) && values.isStatement(at));
    if (opens) {
      if (isAfter != null && isAfter(last, i)) break;
      at = last = values.read(at, text.length, unclosed: values.lastBracket, inBracket: true);
    }
    i = text.indexOf('[', at);
  }
  return values.hidden();
}

const _dash = ' - ';
// the first line of the stack, or another one: what the driver said ends before it
final _frame = RegExp(r'(?:\n|\\n)[\s\u0085]{1,20}at ');

/// The first word of a statement.
final firstWord = RegExp(
  r'(?:insert|replace|merge|update|delete|with|do|call|create|alter|select)(?=[\s\u0085]|\\[nrt])',
  caseSensitive: false,
);

/// What Go puts between the statement and the error: `insert …: Error 1062 (23000): Duplicate entry …`.
final said = RegExp(
  r': (?=Error \d{4}(?: \(\w{5}\))?: |ERROR: |ERROR \d{4} |pq: |SQLSTATE\[|SQL logic error|near "|'
  '(?:no such (?:table|column): |(?:UNIQUE|NOT NULL|CHECK|FOREIGN KEY) constraint failed))',
);

/// knex's `insert into … values ('ana') - duplicate key …`, anywhere in the text, and the same with a colon in the
/// place of the dash when what comes after it is a database's error. The statement ends at the last of them, or at the
/// colon when there is one, which is surer: with [toLast], at the last one always, for a value may have the other.
String hideBeforeError(String text, {bool mysql = false, Sentences? sentences, bool toLast = false}) {
  final isAfter = sentences?.call(text);
  final values = Values(text, mysql: mysql);
  var near = _nextNear(text, 0);
  var error = find(said, text, 0);
  var first = find(firstWord, text, 0);
  for (var at = 0; at < text.length;) {
    final end = find(_frame, text, at);
    final next = end + 1;
    final dash = end - _dash.length < at ? -1 : text.lastIndexOf(_dash, end - _dash.length);
    var colon = -1;
    for (; error < end; error = find(said, text, error + 1)) {
      if (error >= at) colon = error;
    }
    final last = max(dash, colon);
    if (last < at) {
      at = next;
      continue;
    }
    if (near != null && near.start < at) near = _nextNear(text, at);
    // with the database's word that it is a statement, its first word is enough, or the wrong one
    final isNear = near != null && near.start <= last;
    final isSure = isNear && text.startsWith(_dash, near.start);
    var start = isNear ? _wrongWord(text, near.word, at, near.start) ?? last : last;
    if (first < at) first = find(firstWord, text, at);
    while (first < start) {
      if (_startsWord(text, first) && (isSure || values.isStatement(first, last))) {
        start = first;
      } else {
        first = find(firstWord, text, first + 1);
      }
    }
    if (start < last && isAfter != null && isAfter(at, start)) break;
    final stop = toLast || colon <= start ? last : colon;
    at = start >= last
        ? next
        : max(next, values.read(start, stop, unclosed: (from) => from <= stop ? stop : text.length));
  }
  return values.hidden();
}

final _beforeNear = RegExp(r' - |: (?:Error \d|ERROR|pq: |near )');

/// The next ` - `, or colon and error, with ` near "word` after it, on the same line and with no quote between them: a database that did not
/// understand the statement repeats it from the word that is wrong. Each piece between two quotes is read once.
({int start, String word})? _nextNear(String text, int from) {
  var start = find(_beforeNear, text, from);
  while (start < text.length) {
    final end = _nearStop.find(text, start);
    if (end == text.length) return null;
    final near = (text.codeUnitAt(end - 1) == _backslash ? end - 1 : end) - ' near '.length;
    if (near > start && text.codeUnitAt(end) != 0x0A && text.startsWith(' near ', near)) {
      start = find(_beforeNear, text, max(start, near - 250));
      if (start < near) return (start: start, word: _letters.matchAsPrefix(text, end + 1)![0]!);
    }
    start = find(_beforeNear, text, end);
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
const _space = r'(?:[\s\u0085]|\\[nrt])';

/// A space, or up to 20.
const gap = '$_space{1,20}';

/// None, or up to 20.
const maybe = '$_space{0,20}';

/// The name of a table: `"public"."full name"`, users, or with the quotes and the brackets of other databases.
const table = r'(?:"[^"\n]{1,100}"|`[^`\n]{1,100}`|\[[^\]\n]{1,100}\]|[^\s\u0085"`(\[]){1,300}';

/// The other name a statement gives to a table.
const alias =
    '(?:$gap(?:as$gap)?'
    r'(?:\w{1,60}|"[^"\n]{1,60}"|`[^`\n]{1,60}`|\[[^\]\n]{1,60}\]))?';

// What MySQL, SQLite and Postgres take between the first word and the table.

/// `update or ignore`, and the space after it.
const update = 'update$gap(?:(?:or$gap(?:abort|fail|ignore|replace|rollback)|low_priority|ignore|only)$gap){0,2}';

/// `delete quick from`, `delete from only`, and the space after it.
const delete = 'delete(?:$gap(?:low_priority|quick|ignore)){0,3}${gap}from$gap(?:only$gap)?';

/// `replace delayed`.
const replace = 'replace(?:$gap(?:low_priority|delayed))?';

/// The beginning of a statement. The first word is not enough: "select a plan" and "update the app" are not one.
final _statement = RegExp(
  '$maybe(?:'
  '(?:insert(?:$gap\\w{1,20}){0,3}|$replace)${gap}into$gap$table$maybe'
  r'(?:\(|(?:as|values|select|with|default|set|overriding)\b)|'
  'merge${gap}into$gap$table$alias${gap}using\\b|'
  '$delete$table$alias$gap(?:where|using|order|limit|returning)\\b|'
  'with$gap(?:recursive$gap)?$table$maybe(?:\\([^()]{1,1000}\\)$maybe)?as$maybe'
  '(?:(?:not$gap)?materialized$maybe)?\\(|'
  'do$gap(?:cast|convert|sleep|get_lock|release_lock|json_\\w{1,30})\\(|'
  'call$gap[\\w.]{1,300}\\(|'
  '(select)(?=$_space))',
  caseSensitive: false,
);

final _moreWords = RegExp(
  '\\b(?:merge(?=${gap}into\\b)|'
  'update(?=$gap(?:(?:or|low_priority|ignore|only)\\b|[^\\n]{1,300}?\\bjoin\\b))|'
  'delete(?=$gap(?:low_priority|quick|ignore|from${gap}only)\\b)|'
  'replace(?=$gap(?:low_priority|delayed)\\b)|'
  'insert(?=$gap(?:\\w{1,20}$gap){0,3}into$gap\\S{1,300}${gap}as\\b))',
  caseSensitive: false,
);

/// The [text] with `x` in the place of the first word of a `merge` and of the statements with more words than the plain
/// ones.
String blankWords(String text) => text.replaceAllMapped(_moreWords, (m) => 'x' * m[0]!.length);

// These two have an end that may be far, and it is looked for once in the text: without it, a text with the same
// beginning thousands of times would be read again from each one.
const _set = '${gap}set$gap[^\\s\\u0085=]{1,300}$maybe=';
const _password = r'(?:password|identified)\b';
final _farther = [
  for (final (start, end) in [('update$gap', _set), ('(?:create|alter)$gap(?:user|role)$gap', _password)])
    (
      RegExp('$maybe$start', caseSensitive: false),
      RegExp('$maybe$start[^\\n]{1,300}?$end', caseSensitive: false),
      RegExp(end, caseSensitive: false),
    ),
];

/// How far that end is from where it starts, at most: the characters in between and the spaces, written out.
const _far = 500;

/// What a `select` starts with when it reads from no table: a literal, a function or an operation.
final _selected = RegExp(
  '$gap(?:'
  r'''\\?['"$]|'''
  '\\($maybe(?:[\'"\\d(]|select\\b)|'
  '\\d[\\w.]{0,300}(?:$maybe(?:[,)]|::)|$gap(?:as\\b|[-+*/%]$gap[\'"\\d]))|'
  '[\\w.]{1,300}(?:$maybe(?:[,(=<>|]|!=|::)|$gap[+*/%~]$gap))',
  caseSensitive: false,
);
final _from = RegExp('${_space}from$gap["`\\[(\\\\A-Za-z_$wide]', caseSensitive: false);

// ----- its values -----

const _single = 0x27;
const _double = 0x22;
const _backtick = 0x60;
const _backslash = 0x5C;

/// The pieces of a statement: what opens a value, a placeholder, a number, and the words, whose digits stay.
final _piece = RegExp(
  r'''['"\[\]{]|\\[nrt]|\$(?:[A-Za-z_'''
  '$wide][\\w$wide]*)?\\\$|[\$?:]\\d+|#?\\.?\\d|[A-Za-z_\$@#$wide][\\w\$@#$wide]*(?:\\.\\d\\w*)?',
);
final _exponent = RegExp(r'[+-]\d+');
final _notInNumber = _Chars('')..except('$_alphanumeric.');

/// A digit, or the dot before one.
bool _isNumber(int c) => (c >= 0x30 && c <= 0x39) || c == 0x2E;

/// How long the query took, `5.1ms`, which is no value of it.
final _took = RegExp('\\d+(?:\\.\\d+)?(?:ms|[uµμn]?s)(?![\\w$wide])');

/// The list or the object with the parameters: ` [["email", "ana"]]`, ` ["ana", 7]`, ` {"bindings": […]}`. A name of
/// SQL Server is between brackets too, and starts with a letter: `from [users]`.
final _parameters = RegExp(
  r"""[\s\u0085](?:\[(?=[\s\u0085]{0,20}(?:\\?["'`]|[\d[{(<~%#-]|(?:nil|null|none|true|false)\b))|\{(?=[\s\u0085]{0,20}\\?["']))""",
  caseSensitive: false,
);
final _afterEscape = RegExp(r'(?:^|[^\w$])escape(?:[\s\u0085]|\\[nrt]){0,20}$', caseSensitive: false);
final _aSpace = RegExp(r'[\s\u0085]');

/// What a mobile app writes before the list, whose values may have no quotes: `… = ? args: [ana, 41]`.
final _label = RegExp(
  r'[^\w](?:args|bindArgs|arguments|params|parameters|bindings)[\s\u0085]{0,2}(?::|=>?)?[\s\u0085]{0,2}$',
  caseSensitive: false,
);

/// The mark of a parameter: `?`, `$1`, `%s`, `%(name)s`, `:name`, `@name`.
final placeholder = RegExp(r'\?|\$\d|%s|%\(\w|[\s\u0085(=,]:[a-z]|@\w', caseSensitive: false);

final _tableAt = RegExp('\\b(?:from|into|update|join|table)$gap', caseSensitive: false);

final _updated = RegExp(update, caseSensitive: false);

/// The text with the values found in its statements hidden, in order.
class Values {
  /// Of [text], from its start on.
  Values(this.text, {this.mysql = false});

  /// The whole text.
  final String text;

  /// What is between double quotes is a text, and never a name.
  final bool mysql;
  final _hidden = <(int, int)>[];
  late final _seek = Seeker(text);

  /// The same as [mysql], in the statement being read.
  late var _areTexts = mysql;

  /// The text, without what was found so far. One rule may hide again what another one hid, or a piece of it.
  String hidden() {
    if (_hidden.isEmpty) return text;
    _hidden.sort((a, b) => a.$1 - b.$1);
    final out = StringBuffer();
    var done = 0;
    for (final (from, to) in _hidden) {
      if (from >= done) {
        out
          ..write(text.substring(done, from))
          ..write(redacted);
      }
      done = max(done, to);
    }
    return (out..write(text.substring(done))).toString();
  }

  /// Hides everything from [from] to [to].
  void cover(int from, int to) {
    if (to > from) _hidden.add((from, to));
  }

  /// Whether a statement starts at [at]. The table of a `select` comes [before] what follows the statement.
  bool isStatement(int at, [int? before]) {
    final found = _statement.matchAsPrefix(text, at);
    if (found == null) {
      return _farther.any((it) {
        final start = it.$1.matchAsPrefix(text, at);
        return start != null && _seek(it.$3, at) < start.end + _far && it.$2.matchAsPrefix(text, at) != null;
      });
    }
    if (found[1] == null) return true;
    return _selected.matchAsPrefix(text, found.end) != null || _seek(_from, found.end) < (before ?? text.length);
  }

  /// Hides the values that start before [to], or before the bracket that closes, and returns where it stopped: the
  /// last may end after it. [unclosed] says where a value that never closes ends. In the [log] of a query, its
  /// parameters come after it, and how long it took stays. With [texts], the ORM writes its values between double quotes,
  /// unless its names are: where the table is between them. The statement has its [start] before [from], when it is read
  /// from further on.
  int read(
    int from,
    int to, {
    int Function(int from)? unclosed,
    bool inBracket = false,
    bool log = false,
    bool texts = false,
    int? start,
  }) {
    int whereCut(int start) => unclosed == null ? text.length : unclosed(start);
    if (!mysql) {
      final quote = _tableQuote(start ?? from, to);
      _areTexts = quote == _backtick || (texts && quote != _double);
    }
    var depth = 1;
    var last = from;
    for (var m = _match(_piece, text, from); m != null && m.start < to;) {
      final at = m.start;
      var end = m.end;
      switch (text.codeUnitAt(at)) {
        case 0x5B || 0x7B when log && _opensParameters(start ?? from, at):
          end = _readParameters(end);
        case 0x5B:
          depth++;
        case 0x5D:
          depth--;
          if (depth == 0 && inBracket) return end;
        case _single || _double:
          end = _readQuoted(at, whereCut);
        // `$$ana$$`, `$tag$ana$tag$`
        case 0x24 when text.codeUnitAt(end - 1) == 0x24:
          if (end - at > 1) {
            final close = _indexOf(text, m[0]!, end);
            end = close == text.length ? whereCut(end) : close + end - at;
            cover(at, end);
          }
        // `a[1:3]`
        case 0x3A when at > from && _inValue.has(text.codeUnitAt(at - 1)):
          end = _numberEnd(at + 1);
          cover(at + 1, end);
        case final c when _isNumber(c) || (c == 0x23 && end > at + 1 && _isNumber(text.codeUnitAt(at + 1))):
          final first = c == 0x23 ? at + 1 : at;
          final took = log ? _took.matchAsPrefix(text, first) : null;
          end = took?.end ?? _numberEnd(first);
          if (took == null) cover(first, end);
      }
      last = end;
      m = _match(_piece, text, end);
    }
    return max(to, last);
  }

  /// What comes before the name of the first table, from [start] on and before [to]: a quote, or something else.
  int? _tableQuote(int start, int to) {
    final at = _seek(_tableAt, start);
    if (at >= to) return null;
    // update ignore `users`
    final updated = _updated.matchAsPrefix(text, at);
    if (updated != null && _quoteAt(updated.end) == _backtick) return _backtick;
    return _quoteAt(_tableAt.matchAsPrefix(text, at)!.end);
  }

  /// The character there, whose backslash is written out.
  int? _quoteAt(int at) {
    final end = text.startsWith(r'\', at) ? at + 1 : at;
    return end < text.length ? text.codeUnitAt(end) : null;
  }

  bool _opensParameters(int start, int at) {
    if (at > 0 && _parameters.matchAsPrefix(text, at - 1) != null) return true;
    return text.codeUnitAt(at) == 0x5B &&
        _label.hasMatch(text.substring(max(start, at - 24), at)) &&
        _seek(placeholder, start) < at;
  }

  /// Hides the parameters that open right before [from], up to what closes the last of them in the line, or in the text
  /// for the ones written in more than one. Past the end of the statement too: what looks like one may be in a parameter.
  int _readParameters(int from) {
    final close = text[from - 1] == '[' ? ']' : '}';
    final inLines = from < text.length && _aSpace.matchAsPrefix(text, from) != null;
    final line = inLines ? text.length : _indexOf(text, '\n', from);
    final at = lastIn(text, close, from, line);
    final end = at < 0 ? line : at;
    cover(from, end);
    return min(end + 1, text.length);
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
    final isText = quote == _single || _areTexts;
    final isEscaped = quote == _double && _endsWith(text, r'\', open);
    var end = isEscaped
        ? _escapedEnd(open, isText: isText)
        : isText
        ? _valueEnd(from, quote)
        : _indexOf(text, '"', from);
    if (end == text.length) {
      // the quote that ends a text inside another, with nothing after it, opens no value
      if (_inValue.find(text, from) == end) return end;
      end = unclosed(from);
    }
    if (isText || !_isName(from, end)) cover(from, end);
    while (isEscaped && text.startsWith(r'\', end)) {
      end++;
    }
    return end < text.length && text.codeUnitAt(end) == quote ? end + 1 : end;
  }

  /// Where the value of the `\"` at [open] ends, before the backslashes of the one that closes it.
  int _escapedEnd(int open, {required bool isText}) {
    final from = open + 1;
    if (isText) {
      // in a JSON, a quote of the value has more backslashes than the one that ends it
      var mark = open;
      while (mark > 0 && text.codeUnitAt(mark - 1) == _backslash) {
        mark--;
      }
      final past = closingQuote(text, mark, open);
      return past < 0 ? text.length : past - (from - mark);
    }
    var end = _indexOf(text, r'\"', from);
    while (end < text.length && end > from && text.codeUnitAt(end - 1) == _backslash) {
      end--;
    }
    return end;
  }

  /// `like '%a%' escape '\'`: right after that word, the backslash is the whole value, and escapes no quote.
  bool _isEscapeMark(int from, int quote) =>
      from + 1 < text.length &&
      text.codeUnitAt(from) == _backslash &&
      text.codeUnitAt(from + 1) == quote &&
      (from + 2 == text.length || text.codeUnitAt(from + 2) != quote) &&
      _afterEscape.hasMatch(text.substring(max(0, from - 50), from - 1));

  bool _isName(int from, int to) => to - from <= maxName && nameText.hasMatch(text.substring(from, to));

  /// `''` and `\'` are part of the value, and so is the quote of `'O'Brien'`, which nobody escaped.
  int _valueEnd(int from, int quote) {
    if (_isEscapeMark(from, quote)) return from + 1;
    final stop = quote == _single ? _singleStop : _doubleStop;
    var at = stop.find(text, from);
    while (at < text.length) {
      final next = at + 1 < text.length ? text.codeUnitAt(at + 1) : 0;
      if (text.codeUnitAt(at) == _backslash || next == quote) {
        at += 2;
      } else if (_inValue.has(next)) {
        at++;
      } else {
        return at;
      }
      at = stop.find(text, at);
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

/// Where [pattern] is from [from] on, or the end of the text.
int find(RegExp pattern, String text, int from) => _match(pattern, text, from)?.start ?? text.length;

/// The last [mark] between [from] and [to], or -1. It reads nothing before [from]: a mark that is not there would be
/// looked for up to the beginning of the text, each time.
int lastIn(String text, String mark, int from, int to) {
  final at = to <= from ? -1 : text.substring(from, to).lastIndexOf(mark);
  return at < 0 ? -1 : from + at;
}

/// Where the marks are in one text. The search only goes forward: a mark already found further on, or that is in no
/// other place, is not looked for again. Without this, a text with the same beginning thousands of times would be
/// read to the end each time.
class Seeker {
  /// Of [text], from its start on.
  Seeker(this.text);

  /// The whole text.
  final String text;
  final _found = <Pattern, int>{};

  /// Where [mark] is from [from] on, or the end of the text.
  int call(Pattern mark, int from) {
    final last = _found[mark] ?? -1;
    if (last >= from) return last;
    return _found[mark] = mark is RegExp ? find(mark, text, from) : _indexOf(text, mark as String, from);
  }
}

/// Characters to look for, any of them. An expression costs many times more, and each value asks several times.
class _Chars {
  _Chars(String chars, {this.others = false}) {
    for (final c in chars.codeUnits) {
      _has[c] = true;
    }
  }

  /// The characters outside ASCII too, but the spaces.
  final bool others;
  var _isAnyOther = false;
  final _has = List.filled(128, false);

  bool has(int c) => c < 128 ? _has[c] : _isAnyOther || (others && !isSpace(c));

  /// Any but [chars].
  void except(String chars) {
    _isAnyOther = true;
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

final _singleStop = _Chars('\'\\');
final _doubleStop = _Chars('"\\');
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
