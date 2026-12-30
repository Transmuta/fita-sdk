// The queries an ORM logs, without the values in them (`query_logs`, in `contract/driver_text.json`): the query stays,
// and its parameters, written after it, go, with the values the app wrote by hand.
//
// What says that a text is one of them is its shape: what the ORM writes before the query, or a whole statement at the
// beginning of the text or of a line. `User Load balancer (2ms)` and `args=(1, 2)` are the app's own words.

import 'dart:math';

import 'object_text.dart' show closingQuote, color, endOfGroup;
import 'redact.dart' show redacted;
import 'statement_text.dart';

// the colours of a terminal, also written out: some libraries put them in the middle of the query
final _color = RegExp(color, caseSensitive: false);

/// Whether the [text] has the colours of a terminal.
bool hasColors(String text) => text.contains(_color);

/// Any of the words Ecto's query starts with, in an expression that sees the case.
const _ectoVerb =
    '(?:[Ss][Ee][Ll][Ee][Cc][Tt]|[Ii][Nn][Ss][Ee][Rr][Tt]|[Uu][Pp][Dd][Aa][Tt][Ee]|[Dd][Ee][Ll][Ee][Tt][Ee]|'
    '[Ww][Ii][Tt][Hh])';
const _ecto =
    r'QUERY (?:OK|ERROR)(?=[^\n]{0,300} db=\d)[^\n]{0,500}?(?:\n|\\n| (?='
    '$_ectoVerb'
    r'[\s\u0085]))';

/// What comes before a query, and nothing else.
const _certain = [
  // Ecto: `QUERY OK source="users" db=0.5ms idle=12.3ms`, and the query in the next line
  _ecto,
  // GORM
  r'\[\d{1,9}(?:\.\d{1,9})?ms\] \[rows:-?\d{0,18}\] ',
  // Prisma, and TypeORM's debug
  'prisma:query ',
  'typeorm:query:(?:log|error|slow) ',
  // EF Core
  r"CommandTimeout='\d{1,9}'\][\s\u0085]{0,4}",
  // knex's debug
  r'''__knexQueryUid\\?["']?: ?\\?["'][\w-]{1,50}\\?["'],[\s\u0085]{0,20}\\?["']?sql\\?["']?: ?\\?["'`]''',
];

/// Sequelize, which writes the parameters after the query with nothing around them: `…; "ana", 41`.
const _sequelize = r'Execut(?:ing|ed) \((?:default|[0-9a-f-]{36})\): ';

/// SQLite did not understand the statement, which comes in the next line, or in GRDB's error between backticks.
const _sqlite = r'": syntax error(?:\n|\\n)|\bwhile executing `';

/// Django: `(0.001) SELECT …; args=('ana',); alias=default`.
const _django = r'\(\d{1,9}\.\d{3}\) ';

/// What an app may write too: only before a statement.
const _maybeQuery = [
  // Rails: `User Load (0.5ms)  SELECT …`
  r'\(\d{1,9}(?:\.\d{1,9})?ms\)[\s\u0085]{1,4}',
  // TypeORM and Drizzle
  r'\b[Qq]uery(?: failed| is slow)?: ',
  // SQLite, with the statement in the next line
  r'\bno such (?:function|table|column|module): [^\n\\]{1,300}(?:\n|\\n)',
  // Hibernate
  'Hibernate: ',
  r'\[Hibernate\] ',
  r'\bSlow query took \d{1,18} milliseconds \[',
  // Hibernate 5
  r"\bSlowQuery: \d{1,18} milliseconds\. SQL: '",
];
final _lead = RegExp('(${_certain.join('|')})|($_sequelize)|($_sqlite)|($_django)|${_maybeQuery.join('|')}');

/// Any of the words a query starts with, for a log that is known to be of one.
final _verb = RegExp(
  r'[\s\u0085]*(?:select|insert|replace|merge|update|delete|with|call|do|create|alter|drop|set|show|explain|pragma|truncate|'
  r'values|exec|execute|begin)\b',
  caseSensitive: false,
);

final _writtenWord = RegExp(r'[\s\u0085]{0,20}([a-z]{5,7})[\s\u0085]', caseSensitive: false);

/// One letter away from a statement's first word too, and words of an app: `elect`, `invert 5 images`, `updated 5 users`.
final _words = RegExp(r'^(?:elect|invert|inset|(?:select|insert|update|delete)[sdr])$');

/// Whether [word] is the [other] with one letter missing, added or changed, or with two neighbours swapped.
bool _isNear(String word, String other) {
  if (word == other || (word.length - other.length).abs() > 1) return false;
  var i = 0;
  while (i < word.length && i < other.length && word[i] == other[i]) {
    i++;
  }
  if (word.length < other.length) return word.substring(i) == other.substring(i + 1);
  if (word.length > other.length) return word.substring(i + 1) == other.substring(i);
  if (word.substring(i + 1) == other.substring(i + 1)) return true;
  return i + 1 < word.length &&
      word[i] == other[i + 1] &&
      word[i + 1] == other[i] &&
      word.substring(i + 2) == other.substring(i + 2);
}

/// `selct 'ana'`: a database repeats it, and the ORM logs it, only where something else says that it is a query.
bool _isMisspelt(String text, int at) {
  final word = _writtenWord.matchAsPrefix(text, at)?[1]?.toLowerCase();
  return word != null &&
      !_words.hasMatch(word) &&
      const ['select', 'insert', 'update', 'delete'].any((other) => _isNear(word, other));
}

final _blanks = RegExp(r'[\s\u0085]{0,20}');

/// Where the query was called from, in the next line: `↳ app/models/user.rb:12`. And the stack.
final _caller = RegExp(r'(?:\n|\\n)(?:[\s\u0085]{0,20}↳|[\s\u0085]{1,20}at )');

/// Sequelize's parameters.
final _afterQuery = RegExp(r'; (?=\\*"|[\d{[-]|(?:null|true|false)\b)');

/// Django's.
final _args = RegExp(r'; args=(?=[[({])');

/// SQLAlchemy's, in a log of their own: `[generated in 0.00012s] ('ana', 41)`.
final _engine = RegExp(
  r'\[(?:generated in|cached since|insertmanyvalues|no key|caching disabled|raw sql|dialect [^\s\u0085]{1,100} does not support caching)'
  r'(?: [^\]\n]{1,200})?\] (?=[[({])',
);

/// The same with the logger's name to say it: an older SQLAlchemy's parameters, and the rows it read.
final _row = RegExp(r'[\s\u0085]*(?:Row )?(?=[[({])');

final _hiddenBefore = RegExp(r'(?:[\s\u0085]*\[redacted\])*');

/// Only that, from the start to the end: `[app] (0.001) SELECT …` is not. What closes it is the pair of what opens it
/// ([_rowCloser]): `[2026-12-28] insert … ('ana')` is not one either.
final _wholeRow = RegExp(
  r'''^[\s\u0085]*(?:Row )?[[({][\s\u0085]*(?:["'\d[({<-]|\w+\(|None|True|False|nil|null|true|false)[\s\S]*[\])}][\s\u0085]*$''',
);

/// The database's name, which ends the line in the newer ones, and may be written in a value of the older ones.
final _aliasEnd = RegExp(r'''^; alias=[^\s\u0085'"()[\]{},;]+[\s\u0085]*$''');
const _closers = {'[': ']', '(': ')', '{': '}'};

const _condition =
    'where$gap'
    r'[^\n]{0,300}?(?:[=<>]|\bin'
    '$maybe\\(|\\bi?like\\b|\\bbetween\\b|\\bis$gap(?:not$gap)?null\\b)';

/// `left join b on`.
const _joined = '(?:(?:left|right|full|inner|outer|cross|natural)$gap){0,3}join$gap$table$alias$gap(?:on|using)\\b';

/// What follows the table of a `select`, in a statement and not in a sentence ("select a plan from the list").
final _afterTable = RegExp(
  '${gap}from$gap$table$alias(?:,$maybe\\($maybe(?:values)$maybe\\(|$gap(?:$_condition|'
  '$_joined|'
  '(?:order|group)${gap}by\\b|'
  '(?:limit|offset)$gap[\\d\$?:@]))',
  caseSensitive: false,
);

/// The other statements, when nothing else says that the text is one.
final _whole = RegExp(
  '(?:(?:insert(?:$gap\\w{1,20}){0,3}|$replace)${gap}into$gap$table(?:${gap}as$gap[\\w"]{1,60})?$maybe'
  '(?:\\([^()]{1,2000}\\)$maybe)?'
  r'(?:values|select|default|overriding|set)\b|'
  '$update$table$alias(?:$gap$_joined[^\\n]{1,300}?)?${gap}set$gap[^\\s\\u0085=]{1,300}$maybe=|'
  '$delete$table$alias$gap(?:$_condition|using\\b)|'
  'merge${gap}into$gap$table$alias${gap}using(?:$maybe\\($maybe(?:select|values|with)\\b|'
  '$gap$table$alias${gap}on\\b[^\\n]{1,300}?=)|'
  'with$gap(?:recursive$gap)?$table$maybe(?:\\([^()]{1,1000}\\)$maybe)?as$maybe'
  '(?:(?:not$gap)?materialized$maybe)?\\($maybe(?:select|insert|update|delete|values)\\b|'
  'do$gap(?:cast|convert|sleep|get_lock|release_lock|json_\\w{1,30})\\()',
  caseSensitive: false,
);
final _from = RegExp('${gap}from$gap', caseSensitive: false);

/// What may be before a whole statement: the beginning, a line, or what a logger writes (`DEBUG: `, `[db] `).
final _before = RegExp(r'(?:^|\n|\\n|[:\])>|]|\*/)[\s\u0085]{0,4}$');

/// The same, and what joins one text to another: a list, a quote, a ` - `, Go's and Java's errors.
final _joinedBy = RegExp(
  r'''(?:^|\n|\\n|[:\])>|;,([]|\*/|["'`]|[\s\u0085]-|caused by)[\s\u0085]{0,4}$''',
  caseSensitive: false,
);

/// A library's error, whose statement ends where it says.
bool _isRepeated(String text, int at) => const ['[SQL: ', '### SQL: ', 'Failed query: '].any((mark) {
  return at >= mark.length && text.startsWith(mark, at - mark.length);
});

/// The end of what [pattern] matches at [at], or [at] when it does not.
int _after(RegExp pattern, String text, int at) => pattern.matchAsPrefix(text, at)?.end ?? at;

/// The start of a whole statement from [at] on, with nothing [before] it that says so.
int _wholeStatement(String text, [int at = 0, RegExp? before]) {
  final starts = before ?? _before;
  var from = -1;
  for (var i = find(firstWord, text, at); i < text.length; i = find(firstWord, text, i + 1)) {
    if (_isRepeated(text, i) || !starts.hasMatch(text.substring(max(0, i - 13), i))) continue;
    if (_whole.matchAsPrefix(text, i) != null) return i;
    // only one of the first words starts with an `s`
    if (text.codeUnitAt(i) | 0x20 != 0x73) continue;
    if (from < i) from = find(_from, text, i);
    if (from < text.length && _afterTable.matchAsPrefix(text, from) != null) return i;
  }
  return text.length;
}

/// ` - ` and what a driver says, and not the rest of a subtraction (`a - b and`).
final _byDash = RegExp(
  r''' - (?![\w."$?:]+[\s\u0085]*(?:$|[,)=<>;+*/|-]|(?:and|or|from|as|then|where|order|group|limit)\b))(?=[A-Za-z])''',
  caseSensitive: false,
);

/// What comes after the comments at [at]: some libraries write them before the statement.
int _afterComments(String text, int at, Seeker seek) {
  var from = at;
  for (var open = _after(_blanks, text, from); text.startsWith('/*', open); open = _after(_blanks, text, from)) {
    final end = seek('*/', open + 2);
    if (end == text.length) break;
    from = end + 2;
  }
  return from;
}

/// What closes the group that opens at [open]: the last one of the line, since a value has them too.
int _lastCloser(String text, int open, int to) {
  final at = lastIn(text, _closers[text[open]]!, open + 1, to);
  return at < 0 ? to : at;
}

int _lineOf(String text, int at) {
  final end = text.indexOf('\n', at);
  return end < 0 ? text.length : end;
}

final _mayBe = RegExp(
  r'select|insert|update|delete|replace|merge|with[\s\u0085]|cast\(|call[\s\u0085]|do[\s\u0085]|create[\s\u0085]|'
  r'alter[\s\u0085]|\] [[({]|\[rows:|execut|syntax error|'
  r'args=|query|hibernate|\dms\)|\.\d{3}\) ',
  caseSensitive: false,
);

/// Whether the [text] is one that is worth reading: it has the word of a statement, or of what an ORM writes.
bool mayBeQueryLog(String text) => text.contains(_mayBe);

/// The log of a query without its values. [isQuery] is when the logger's name says it is one, and [gorm], when it is
/// GORM's. With [sentences], it stops at the first query that comes after one. With [onlyLeads], a statement with nothing
/// before it that says that it is one is not read.
String hideQueryLog(
  String text, {
  required bool isQuery,
  required bool mysql,
  bool gorm = false,
  Sentences? sentences,
  bool onlyLeads = false,
}) {
  if (!isQuery && !mayBeQueryLog(text)) return text;
  final plain = hasColors(text) ? text.replaceAll(_color, '') : text;
  final log = _QueryLog(plain, isQuery, mysql, gorm, sentences?.call(plain))..read(onlyLeads: onlyLeads);
  final out = log._values.hidden();
  return log._found || (isQuery && out != plain) ? out : text;
}

/// What sqflite writes after the statement of a call, in its own log.
final _callEnd = RegExp(r', (?:result: |id: \d|sw: )');

final _quoteBefore = RegExp(r'''\\*["'`]$''');

/// The values of every whole statement of the [text], and not only of the first one: errors come one inside another, and
/// a log may have many. Each ends where the driver says something, at the start of a log, or at the quote it is between.
/// [isJoined] says that the text has something of a database's already: only then does a ` - ` or a `; ` start another
/// one, as in an app's own `job 7 - insert …` it does not.
String hideEachStatement(String text, {required bool mysql, required bool gorm, required bool isJoined}) {
  if (!mayBeQueryLog(text)) return text;
  final before = isJoined ? _joinedBy : _before;
  final values = Values(text, mysql: mysql);
  final seek = Seeker(text);
  final leads = _Leads(text, false);
  for (var at = _wholeStatement(text, 0, before); at < text.length;) {
    final mark = _quoteBefore.firstMatch(text.substring(max(0, at - 12), at))?[0] ?? '';
    final past = mark.isEmpty ? -1 : closingQuote(text, at - mark.length, at - 1);
    final quote = past < 0 ? text.length : past - mark.length;
    var end = at;
    int to;
    do {
      to = [
        quote,
        leads.next(end)?.start ?? text.length,
        for (final stop in [_caller, _byDash, said, _callEnd]) seek(stop, end),
      ].reduce(min);
      if (to < end) break;
      end = values.read(end, to, log: true, texts: gorm, start: at);
    } while (end > to);
    at = _wholeStatement(text, max(to, at + 1), before);
  }
  return values.hidden();
}

/// The [text] of an ORM's logger without its values, when it is only a row, or an older SQLAlchemy's parameters:
/// `('ana', 41)`.
String hideQueryRow(String text) => _hideRow(text, (plain, row) {
  if (!_wholeRow.hasMatch(plain) || _rowCloser(plain, row) != plain.trimRight().length - 1) return false;
  return (_Leads(plain, true).next(0)?.start ?? plain.length) > row;
});

/// The [text] of an ORM's logger, already read, without what the bracket it opens with has: what may be a row, and may
/// be the app's words before a whole statement (`[db] select …`). Not when an ORM's words are in it, as in
/// `[1] Query: select …`.
String hideOpening(String text) => _hideRow(text, (plain, row) => _Leads(plain, true).next(0) == null);

String _hideRow(String text, bool Function(String plain, int row) isOne) {
  final plain = hasColors(text) ? text.replaceAll(_color, '') : text;
  // after what is already hidden
  final row = _after(_row, plain, _after(_hiddenBefore, plain, 0));
  if (row == plain.length || !_closers.containsKey(plain[row]) || plain.startsWith(redacted, row)) return text;
  if (!isOne(plain, row)) return text;
  final to = _rowCloser(plain, row) ?? plain.length;
  return '${plain.substring(0, row + 1)}$redacted${plain.substring(to)}';
}

/// What closes the row that opens at [open]. The bracket of what is already hidden closes nothing.
int? _rowCloser(String text, int open) {
  for (var end = text.length; ;) {
    final at = lastIn(text, _closers[text[open]]!, open + 1, end);
    if (at < 0) return null;
    end = at - redacted.length + 1;
    if (end < 0 || !text.startsWith(redacted, end)) return at;
  }
}

/// Where a log of a query starts, and where the query does, or the parameters of SQLAlchemy.
typedef _Lead = ({int start, int end, bool isEngine, RegExp? parameters, bool texts});

/// The next lead from a place on, which only goes forward. One with no query after it, where an app may write it, is not
/// one.
class _Leads {
  _Leads(this.text, this.isQuery);

  final String text;
  final bool isQuery;
  late final _values = Values(text);
  late final _seek = Seeker(text);
  _Lead? _query;
  _Lead? _parameters;
  var _hasQuery = true;
  var _hasParameters = true;

  _Lead? next(int at) {
    if (_hasQuery && (_query == null || _query!.start < at)) _hasQuery = (_query = _nextQuery(at)) != null;
    if (_hasParameters && (_parameters == null || _parameters!.start < at)) {
      final m = _engine.allMatches(text, min(at, text.length)).firstOrNull;
      _parameters = m == null ? null : (start: m.start, end: m.end, isEngine: true, parameters: null, texts: false);
      _hasParameters = m != null;
    }
    final (a, b) = (_query, _parameters);
    return a == null || (b != null && b.start <= a.start) ? b : a;
  }

  _Lead? _nextQuery(int at) {
    for (final m in _lead.allMatches(text, min(at, text.length))) {
      if (!_startsQuery(m)) continue;
      final parameters = m[2] != null
          ? _afterQuery
          : m[4] != null
          ? _args
          : null;
      return (start: m.start, end: m.end, isEngine: false, parameters: parameters, texts: m[0]!.contains('[rows:'));
    }
    return null;
  }

  bool _startsQuery(Match m) {
    if (_isRepeated(text, m.end)) return false;
    if (m[1] != null) return true;
    final start = _afterComments(text, m.end, _seek);
    final isDjango = m[4] != null;
    if (_values.isStatement(start) || _isMisspelt(text, start)) return true;
    if (isDjango && _seek('; alias=', start) < text.length) return true;
    final isOne = isQuery || m[2] != null || m[3] != null || (isDjango && _seek('; args=', start) < text.length);
    return isOne && _verb.matchAsPrefix(text, start) != null;
  }
}

class _QueryLog {
  _QueryLog(this.text, this.isQuery, this.mysql, this.gorm, this.isAfter);

  /// The text, without its colours.
  final String text;
  final bool isQuery;
  final bool mysql;
  final bool gorm;
  final IsAfterSentence? isAfter;
  late final _values = Values(text, mysql: mysql);
  late final _seek = Seeker(text);
  late final _leads = _Leads(text, isQuery);
  var _found = false;

  /// Hides the query that starts at [from], up to where it was called from, and the [parameters] after it. What looks
  /// like any of them inside a value is not one. [isBare] is when nothing before the query says that it is one: what
  /// comes after it may be what the driver says. [isFirst] is when it is before any lead: it ends at the next one.
  /// Returns where it stopped.
  int _hideQuery(int from, {RegExp? parameters, bool isBare = false, bool isFirst = false, bool texts = false}) {
    _found = true;
    var at = from;
    while (true) {
      final opens = parameters == null ? text.length : _seek(parameters, at);
      var to = min(_seek(_caller, at), opens);
      if (isBare) to = min(to, min(_seek(_byDash, at), _seek(said, at)));
      final next = isFirst ? _leads.next(at)?.start ?? 0 : 0;
      if (next > 0) to = min(to, next);
      at = _values.read(at, to, log: true, texts: texts || gorm, start: from);
      if (at > to) continue;
      if (parameters == null || to == text.length || to != opens) return to;
      final open = _after(parameters, text, opens);
      final end = parameters == _args ? _lineOf(text, open) : text.length;
      if (parameters == _afterQuery) {
        _values.cover(open, end);
      } else {
        final alias = lastIn(text, '; alias=', open, end);
        final isAlias = alias > open && _aliasEnd.hasMatch(text.substring(alias, end));
        _values.cover(open + 1, _lastCloser(text, open, isAlias ? alias : end));
      }
      return end;
    }
  }

  void read({required bool onlyLeads}) {
    // what comes first is what the text is: a lead further on may be in a value, which anybody writes
    final first = _leads.next(0)?.start ?? text.length;
    var at = 0;
    if (onlyLeads) {
      at = 0;
    } else if (isQuery && first > 0 && _startsAsQuery(_afterComments(text, 0, _seek))) {
      at = _hideQuery(0, isFirst: true);
    } else {
      final whole = _wholeStatement(text);
      final isStatement = whole < first && !(isAfter?.call(0, whole) ?? false);
      if (isStatement) at = _hideQuery(whole, isBare: true, isFirst: true);
    }
    for (var lead = _leads.next(at); lead != null; lead = _leads.next(at)) {
      if (isAfter?.call(at, lead.start) ?? false) return;
      if (lead.isEngine) {
        _found = true;
        at = _lastCloser(text, lead.end, _lineOf(text, lead.end));
        _values.cover(lead.end + 1, at);
      } else {
        at = _hideQuery(lead.end, parameters: lead.parameters, texts: lead.texts);
      }
    }
  }

  bool _startsAsQuery(int start) => _verb.matchAsPrefix(text, start) != null || _isMisspelt(text, start);
}

/// The loggers that only write queries, or where the queries go, by how their name starts.
const queryLoggers = [
  'django.db.backends',
  'sqlalchemy.engine',
  'org.hibernate.sql',
  'org.hibernate.sql_slow',
  'org.hibernate.type',
  'org.hibernate.orm.jdbc',
  'microsoft.entityframeworkcore.database.command',
  'activerecord',
  'ecto',
  'gorm',
  'prisma',
  'typeorm',
  'sequelize',
  'knex',
  'drizzle',
  'doctrine',
];

/// Whether this is the name of the logger of an ORM's queries.
bool isQueryLogger(Object? name) {
  if (name is! String) return false;
  final lower = name.toLowerCase();
  return queryLoggers.any((it) => lower == it || lower.startsWith('$it.') || lower.startsWith('$it:'));
}

const _binds = {
  'params',
  'parameters',
  'binds',
  'bind',
  'bindings',
  'args',
  'values',
  'replacements',
  // the row, in what Sequelize gives its logger
  'instance',
};
const _queries = {'sql', 'query', 'statement', 'raw'};

/// Whether the field is the one with a query's parameters.
bool isBind(String name) => _binds.contains(name.toLowerCase());

/// Whether the field is the one with the query.
bool isQueryField(String name) => _queries.contains(name.toLowerCase());

/// The piece of a query alone (`where`, in what Sequelize gives its logger), without its values.
String hidePiece(String text) => (Values(text)..read(0, text.length)).hidden();

/// Whether the object has a query, with its parameters beside it. Sequelize's has them alone, and is known by its two
/// flags.
bool hasQuery(Map<String, Object?> fields) {
  if (fields['plain'] is bool && fields['raw'] is bool) return true;
  return fields.entries.any((field) {
    final text = field.value;
    if (text is! String || !isQueryField(field.key)) return false;
    return _startsStatement(text) || (isGorm(fields) && _isMisspelt(text, _afterComments(text, 0, Seeker(text))));
  });
}

bool _startsStatement(String text) => Values(text).isStatement(_afterComments(text, 0, Seeker(text)));

/// Whether it is what GORM gives a structured logger: `{duration: 0.387ms, rows: 2, sql: …}`.
bool isGorm(Map<String, Object?> fields) =>
    fields['sql'] is String && fields.containsKey('rows') && fields.containsKey('duration');

/// Whether an item's [message] is a query that waits for its parameters: `select … where "email" = ?`, which some
/// libraries have in the fields beside it ([isListed]).
bool waitsForParameters(Object? message) =>
    message is String && message.contains(placeholder) && _startsStatement(message);

final _numbered = RegExp(r'^\d{1,9}$');

/// Whether the field has the parameters of the query in the message: numbered, or a list of them.
bool isListed(String name, Object? value) {
  if (_numbered.hasMatch(name)) return true;
  if (name.toLowerCase() != 'context') return false;
  return value is Iterable || (value is Map && value.keys.every((key) => _numbered.hasMatch('$key')));
}

// ----- an object with a query, turned into text -----

/// A field with a query or with its parameters: `"sql":"`, `{ params: [`.
final _queryField = RegExp(
  '(?:^|[\\s\\u0085,{([])(\\\\*["\'])?(?:(${_queries.join('|')})|(?:${_binds.join('|')}))(\\\\*["\'])?'
  r'''[\s\u0085]{0,4}(?:=>|:)[\s\u0085]{0,20}(\\*["'`]|[[{]|-?\d[\w.]*)''',
  caseSensitive: false,
);
final _fieldName = RegExp('sql|query|statement|raw', caseSensitive: false);
final _opensGroup = RegExp(r'[{[]');

typedef _Field = ({bool isQuery, int from, int end});

/// An object with a query, turned into text: `{"query":"select … = ?","bindings":["ana"],"time":0.5}`. The query stays
/// without its values, and the parameters go. With no statement in it, the text is the app's.
String hideQueryFields(String text, {required bool mysql, Sentences? sentences}) {
  if (!text.contains(_fieldName) || !text.contains(_opensGroup)) return text;
  // knex's, which has a rule of its own
  if (text.contains('__knexQueryUid')) return text;
  final values = Values(text);
  final isAfter = sentences?.call(text);
  final fields = <_Field>[];
  var next = 0;
  for (var m = _nextField(text, 0); m != null; m = _nextField(text, next)) {
    next = m.end;
    final field = _readField(text, m, values);
    if (field == null) continue;
    if (field.isQuery && (isAfter?.call(fields.lastOrNull?.end ?? 0, m.start) ?? false)) break;
    fields.add(field);
    next = max(field.end, next);
  }
  if (!fields.any((field) => field.isQuery)) return text;
  final out = StringBuffer();
  var done = 0;
  for (final (:isQuery, :from, :end) in fields) {
    // each one on its own: a quote that never closes would be looked for in the rest of the text, for each of them
    final value = text.substring(from, end);
    final hidden = isQuery
        ? (Values(value, mysql: mysql)..read(0, value.length)).hidden()
        : value.trim().isEmpty
        ? value
        : redacted;
    out
      ..write(text.substring(done, from))
      ..write(hidden);
    done = end;
  }
  return (out..write(text.substring(done))).toString();
}

Match? _nextField(String text, int from) => from > text.length ? null : _queryField.allMatches(text, from).firstOrNull;

/// The field at [m]: whether it has a query, and where its value is.
_Field? _readField(String text, Match m, Values values) {
  final value = m[4]!;
  final start = m.end;
  final isQuery = m[2] != null;
  if (m[1] != m[3] || text.startsWith(redacted, start - 1)) return null;
  final isQuoted = value.endsWith('"') || value.endsWith("'") || value.endsWith('`');
  if (isQuery && !(isQuoted && values.isStatement(start))) return null;
  if (isQuoted) {
    final past = closingQuote(text, start - value.length, start - 1);
    return (isQuery: isQuery, from: start, end: past < 0 ? text.length : past - value.length);
  }
  if (value != '[' && value != '{') return (isQuery: false, from: start - value.length, end: start);
  final past = endOfGroup(text, start - 1);
  final isClosed = past > start && (text[past - 1] == ']' || text[past - 1] == '}');
  return (isQuery: false, from: start, end: isClosed ? past - 1 : past);
}
