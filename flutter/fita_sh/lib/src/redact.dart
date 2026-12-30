// What does not leave the app (https://fita.sh/docs/sdk, "Privacy").
//
// Every log, error and event goes through here before entering the queue, after `beforeSend`. Two layers:
//
// - **credentials**: password, secret, token, API key, private key, credential, `authorization`, cookie and CSRF,
//   anywhere in the field name; and, in any text, `Bearer …`, a JWT, the value of a URL parameter with a secret's
//   name (`?token=…`), the one of a field of an object the app wrote there (`object_text.dart`) and what a driver
//   writes (`driver_text.dart`): the password in a connection address and the values of the row. `Bearer …`, a JWT and
//   these last two have no option that releases them;
// - **personal data**: CPF, CNPJ, card and CVV, as a whole word of the field name and by the format in any text (a
//   card that passes Luhn, a CPF and a CNPJ with the right check digits). `patterns: false` turns off the search by
//   format.
//
// What cannot be a secret stays: `true`, `false` and a count of tokens (`prompt_tokens: 812`). And `allow` releases
// any exact name, credentials included, with a warning. Which names count is in `policy.dart`.
//
// The field name goes through the same search as the text. Size is capped: text up to 32,768 characters, 10 levels,
// 200 fields per object (in a log, not counting the ones the SDK itself puts in), 100 items per list and 50 thousand
// objects in all. The rules are the ones in `contract/redact.json`, version 2, which the tests read.

import 'dart:math';
import 'dart:typed_data';

import 'driver_text.dart';
import 'error_details.dart';
import 'object_text.dart';
import 'policy.dart';
import 'query_log.dart';
import 'safe.dart';
import 'text.dart';

export 'policy.dart' show Policy;

/// What takes the place of what cannot go out.
const redacted = '[redacted]';

/// The cap on a text, in characters.
const maxString = 32 * 1024;

/// The cap on depth.
const maxDepth = 10;

/// The cap on the fields of an object.
const maxKeys = 200;

/// The cap on the items of a list.
const maxItems = 100;

// Only for a graph where everything points to everything (the nodes of a diagram, the entities of a database): within
// the other caps, 12 such objects would already take hundreds of millions of steps, with the app stopped.
const _maxObjects = 50000;

// Runs of 11 to 19 digits, with a dot, hyphen, slash or space between them, that touch neither an ASCII letter nor
// a digit on either side: a hexadecimal id, the release's SHA or a UUID do not become a document. The cost: a CPF
// glued to letters ("CPF52998224725") is not found in the text (a field with a sensitive name is still hidden by
// its name). "_" does not count as a letter.
final _digitRun = RegExp(r'(^|[^0-9A-Za-z])([0-9](?:[ ./-]?[0-9]){10,18})(?![0-9A-Za-z])');

// A space inside a line (`spaces`, in `contract/redact.json`): `\s` is not the same in every language.
const _space = r'[ \t\v\f\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]';

// The parameter of an address: after ?, &, ; or a space, or at the start of the text (a log writes "token=abc").
// The expression matches only the name and the equals sign, and the secret word is looked up in the name, in
// `_hideParams`. With the word inside it, an address with "key" repeated and without the equals sign made the
// search backtrack at every letter: 33 KB stopped the app for seconds.
final _param = RegExp('(?:^|[?&;\n\r]|$_space)([A-Za-z0-9_-]*)=');
// an unusual space is part of the value: nobody knows which side of it the secret is on
final _paramValue = RegExp('[^&# \t\n\r"\']*');

// `Bearer <token>`: 8 characters of token or more. What is only letters, and short, is a word ("Bearer
// authentication failed"), and stays.
final _bearer = RegExp(
  '(^|[^a-z0-9]|$color)(bearer(?:$color)?$_space+(?:$color)?)([a-z0-9._~+/=-]{8,})',
  caseSensitive: false,
);
final _word = RegExp(r'^[A-Za-z]{1,19}\.?$');

// A bare JWT. What comes before it cannot be from its alphabet: without that, "eyJ" repeated would restart the
// search every three letters.
final _jwt = RegExp('(^|[^A-Za-z0-9_-]|$color)eyJ[A-Za-z0-9_-]+\\.eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]*');

bool _luhn(String digits) {
  var total = 0;
  final n = digits.length;
  for (var i = 0; i < n; i++) {
    var d = digits.codeUnitAt(n - 1 - i) - 48;
    if (i.isOdd) {
      d *= 2;
      if (d > 9) d -= 9;
    }
    total += d;
  }
  return total % 10 == 0;
}

bool _allSame(String d) {
  for (var i = 1; i < d.length; i++) {
    if (d.codeUnitAt(i) != d.codeUnitAt(0)) return false;
  }
  return true;
}

bool _cpfOk(String d) {
  if (_allSame(d)) return false;
  for (var size = 9; size <= 10; size++) {
    var total = 0;
    for (var i = 0; i < size; i++) {
      total += (d.codeUnitAt(i) - 48) * (size + 1 - i);
    }
    final r = (total * 10) % 11;
    if ((r == 10 ? 0 : r) != d.codeUnitAt(size) - 48) return false;
  }
  return true;
}

const _cnpj12 = [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2];
const _cnpj13 = [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2];

bool _cnpjOk(String d) {
  if (_allSame(d)) return false;
  for (var size = 12; size <= 13; size++) {
    final weights = size == 12 ? _cnpj12 : _cnpj13;
    var total = 0;
    for (var i = 0; i < size; i++) {
      total += (d.codeUnitAt(i) - 48) * weights[i];
    }
    final r = total % 11;
    if ((r < 2 ? 0 : 11 - r) != d.codeUnitAt(size) - 48) return false;
  }
  return true;
}

bool _isDocument(String run) {
  final d = run.replaceAll(RegExp('[^0-9]'), '');
  final n = d.length;
  return (n == 11 && _cpfOk(d)) ||
      (n == 14 && _cnpjOk(d)) ||
      // digits that are all the same (an all-zero UUID) pass Luhn, and are not a card
      (n >= 13 && n <= 19 && !_allSame(d) && _luhn(d));
}

/// Whether `Bearer` is in the text, in any case. It is asked of every text, and an expression costs many times more.
bool _hasBearer(String text) {
  for (var at = 0; at <= text.length - 6; at++) {
    if (text.codeUnitAt(at) | 0x20 == 0x62 && text.substring(at, at + 6).toLowerCase() == 'bearer') return true;
  }
  return false;
}

/// The text without what comes after a `Bearer`, and without a JWT.
String _hideTokens(String text) {
  var out = text;
  if (_hasBearer(out)) {
    out = out.replaceAllMapped(_bearer, (m) => _word.hasMatch(m[3]!) ? m[0]! : '${m[1]}${m[2]}$redacted');
  }
  return out.contains('eyJ') ? out.replaceAllMapped(_jwt, (m) => '${m[1]}$redacted') : out;
}

final _anyDigit = RegExp('[0-9]');

/// The text without credentials (`Bearer`, a JWT, the field of an object written in the text and the parameter with
/// a secret's name), always, and without cards, CPF and CNPJ when the [policy] looks for them. The order matters: a
/// document replaced in the middle of a JWT would break it apart, and in `authorization:Bearer abc` the field and the
/// parameter only go up to the space. [known] is what else is known of the text.
String redactText(String value, Policy policy, [Known known = nothingKnown]) {
  var out = value;
  if (out.length > maxString) out = '${cut(out, maxString)}…';
  return _hideSecrets(_aroundSecrets(out, policy, (it) => hideDriverText(it, known)), policy);
}

/// What [read] leaves of the [text], with each secret in it seen whole. [read] hides the values of a statement, and
/// takes a number out of the middle of a secret (`token=8S-4932-joRp…`): what is left would no longer be known as one.
String _aroundSecrets(String text, Policy policy, String Function(String text) read) {
  final tokens = _hideTokens(text);
  final whole = tokens.contains('://') ? hidePasswords(tokens) : tokens;
  final out = read(whole);
  final filled = out == whole ? whole : _fillSecrets(whole, policy);
  return filled == whole ? out : _hideSecrets(read(filled), policy).replaceAll(_filled, redacted);
}

/// The secrets of a text, by the name of the field or of the parameter, and the documents.
String _hideSecrets(String text, Policy policy) {
  // again, for what the colors of a query's log were in
  var out = _hideTokens(text);
  if (out.contains(':') || out.contains('=')) out = hideObjects(out, policy);
  if (policy.patterns && out.contains(_anyDigit)) {
    final sb = StringBuffer();
    var last = 0;
    var changed = false;
    for (final m in _digitRun.allMatches(out)) {
      final run = m.group(2)!;
      if (!_isDocument(run)) continue;
      final start = m.end - run.length;
      sb
        ..write(out.substring(last, start))
        ..write(redacted);
      last = m.end;
      changed = true;
    }
    if (changed) out = (sb..write(out.substring(last))).toString();
  }
  if (out.contains('=')) out = _hideParams(out, policy);
  return out.contains(':') || out.contains('=') ? _hideSpaced(out, policy, _isSecretWord, (_) => redacted) : out;
}

// ----- the secrets, before what reads the text as a statement -----

// It stands for a character of a secret: a letter for whoever reads the text, and one that no text has.
const _fillChar = '\ufdd0';
final _filled = RegExp('$_fillChar+');
// what a quote, a bracket, a comma or a space says of the text around it stays
final _piece = RegExp(r'''[^\s\u0085"'`\\$()[\]{}<>,;|*%?]+''');
final _plainNumber = RegExp(r'^[0-9]+(?:\.[0-9]+)?$');
// what is between quotes or brackets is all of it the secret's; with none, a word may be the statement's
final _closed = RegExp(r'''\\*["'[{]''');

String _fill(String value) {
  if (_plainNumber.hasMatch(value)) return value;
  final isWhole = _closed.matchAsPrefix(value) != null;
  return value.replaceAllMapped(_piece, (m) {
    final piece = m[0]!;
    return (isWhole && piece != 'redacted') || piece.contains(_anyDigit) ? _fillChar * piece.length : piece;
  });
}

/// The text with every secret that has a number in it filled, so that nothing sees the number.
String _fillSecrets(String text, Policy policy) {
  if (!text.contains(':') && !text.contains('=')) return text;
  final out = _hideParams(hideObjects(text, policy, _fill), policy, _fill);
  bool isRead(String value, String next) => !_plainNumber.hasMatch(value) && value.contains(_looseNumber);
  return _hideSpaced(out, policy, isRead, (value) => _fillChar * value.length);
}

// `api_key: 8S-4932-…` and `token = 8S-4932-…`: with a space there, the value may be prose or a column
final _spaced = RegExp('(^|[^\\w-])([\\w-]+)$_space*[:=]$_space*');
final _spacedValue = RegExp(r'''[^\s\u0085"'`\\$()[\]{}<>,;|*%?:=@&#]+''');
// a number in it that isn't the end of a name (`t1.token`): in a statement, it is hidden
final _looseNumber = RegExp(r'^\d|[^\w.]\d');
// from this size on, a word with letters and digits isn't prose
const _minSecret = 16;
final _anyLetter = RegExp('[A-Za-z]');

// before a `(`, it is the name of a function
bool _isSecretWord(String value, String next) =>
    value.length >= _minSecret && next != '(' && value.contains(_anyDigit) && value.contains(_anyLetter);

/// The text with the values [isOne] accepts, among those of a secret's name and one word, covered.
String _hideSpaced(
  String text,
  Policy policy,
  bool Function(String value, String next) isOne,
  String Function(String value) cover,
) {
  final out = StringBuffer();
  var from = 0;
  var at = 0;
  while (true) {
    // the value may be the next name, so the search goes on from it, and not from its end
    final found = _firstFrom(_spaced, text, at);
    if (found == null) break;
    final start = found.end;
    final value = _spacedValue.matchAsPrefix(text, start)?[0];
    at = max(start - 1, found.start + 1);
    if (value == null) continue;
    final end = start + value.length;
    if (!isOne(value, end < text.length ? text[end] : '') || !policy.isSecretName(found[2]!)) continue;
    out
      ..write(text.substring(from, start))
      ..write(cover(value));
    from = at = end;
  }
  return from == 0 ? text : (out..write(text.substring(from))).toString();
}

RegExpMatch? _firstFrom(RegExp expression, String text, int at) {
  final found = expression.allMatches(text, at).iterator;
  return found.moveNext() ? found.current : null;
}

/// The text with the value of each parameter with a secret's name hidden, or with what [cover] says in its place.
String _hideParams(String text, Policy policy, [String Function(String value)? cover]) {
  final out = StringBuffer();
  var from = 0;
  var at = 0;
  while (true) {
    int? secret;
    for (final found in _param.allMatches(text, at)) {
      final name = found.group(1)!;
      if (!policy.isSecretParam(name, null) || _alreadyHidden(text, found.end)) continue;
      final end = _paramValue.matchAsPrefix(text, found.end)!.end;
      if (!policy.isSecretParam(name, bareValue(text.substring(found.end, end)))) continue;
      secret = found.end;
      // the search starts again at the end of the value: the next one's separator is not part of it
      at = end;
      break;
    }
    if (secret == null) break;
    out
      ..write(text.substring(from, secret))
      ..write(cover == null ? redacted : cover(text.substring(secret, at)));
    from = at;
  }
  return from == 0 ? text : (out..write(text.substring(from))).toString();
}

// The [redacted] that is the whole value, not the start of it.
final _hidden = RegExp(r'''\[redacted\](?=[,}\])"' \t\n\r&#]|$)''');

// Has the value that starts at `i` already been redacted as an object's field? It is in quotes, or it is a whole
// [redacted]. Without this, `{id=7, senha=x, nome=Ana}` would lose the comma.
bool _alreadyHidden(String text, int i) => quoteAt(text, i) >= 0 || _hidden.matchAsPrefix(text, i) != null;

/// A copy of the value that can become JSON (maps, lists, texts, numbers, booleans and nulls), already without what
/// cannot go out. Never throws: what cannot be read (a `toString` that throws, a cycle, a strange type) becomes
/// text.
Object? redact(Object? value, Policy policy) => _Walker(policy).walk(value, 0);

/// The text of an app value that goes in as a message, not as a field. A map and a list go out in the format of
/// Dart's `toString` (`{order: 7, password: [redacted]}`), but already redacted: in the finished text, a password
/// with a comma would only be hidden up to it.
String cleanText(Object? value, Policy policy) =>
    value is Map || value is Iterable ? '${redact(value, policy)}' : textOf(value);

// The ids the SDK itself puts in pass untouched when they have the shape of an id: 32 lowercase hexadecimal
// characters in the log's trace_id and in the error's event_id and contexts.trace.trace_id, 16 in the span_id. With
// another shape, in another field or in another type of item, redaction applies as always.
final _traceId = RegExp(r'^[0-9a-f]{32}$');
final _spanId = RegExp(r'^[0-9a-f]{16}$');
final _ids = <String, List<(List<String>, RegExp)>>{
  'log': [
    (['trace_id'], _traceId),
    (['span_id'], _spanId),
  ],
  'error': [
    (['event_id'], _traceId),
    (['contexts', 'trace', 'trace_id'], _traceId),
    (['contexts', 'trace', 'span_id'], _spanId),
  ],
};

// The fields the SDK itself puts in a log, besides the `flag.<name>` ones. They are left out of the cap on fields,
// which is for the app's fields: counted together, a log with 200 fields lost its own message.
const _logFields = {
  'dt', 'level', 'message', 'service', 'env', 'release', 'user_id', 'trace_id', 'span_id', 'logger', 'screen', //
};

// The binary's id (`debug_meta.images`) also passes, in the shape of a build id or of a UUID: with many digits in a
// row, it looks like a card, and without it the stack cannot be translated.
final _imageId = RegExp(r'^(?:[0-9a-f]{32,64}|[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})$');

void _keepImageIds(Map<String, Object?> data, Map<String, Object?> clean) {
  final from = _dig(data, const ['debug_meta', 'images']);
  final to = _dig(clean, const ['debug_meta', 'images']);
  if (from is! List || to is! List) return;
  for (var i = 0; i < to.length && i < from.length; i++) {
    final image = from[i];
    final kept = to[i];
    if (kept is! Map) continue;
    for (final name in const ['debug_id', 'code_id']) {
      final id = _dig(image, [name]);
      if (id is String && _imageId.hasMatch(id) && kept.containsKey(name)) kept[name] = id;
    }
  }
}

/// What is at [path] inside [value], or `null`.
Object? _dig(Object? value, Iterable<String> path) {
  var node = value;
  for (final name in path) {
    if (node is! Map) return null;
    final map = node;
    node = attempt<Object?>(() => map[name], null);
  }
  return node;
}

/// The data of an item (`type`: "log", "error", "event") redacted, with the SDK's ids untouched.
Map<String, Object?> redactItem(String type, Map<String, Object?> data, Policy policy) {
  final known = attempt<Known>(
    () => (mysql: _isMysqlItem(data), query: type == 'log' && isQueryLogger(data['logger']), gorm: false),
    nothingKnown,
  );
  final walked = _Walker(policy, log: type == 'log').walk(data, 0, known);
  final clean = walked is Map<String, Object?> ? walked : <String, Object?>{};
  for (final (path, shape) in _ids[type] ?? const <(List<String>, RegExp)>[]) {
    final value = _dig(data, path);
    if (value is! String || !shape.hasMatch(value)) continue;
    final parent = _dig(clean, path.take(path.length - 1));
    if (parent is Map<String, Object?> && parent.containsKey(path.last)) parent[path.last] = value;
  }
  if (type == 'error') _keepImageIds(data, clean);
  return clean;
}

// what MongoDB says of a document that does not pass the collection's validation: the value it had
final _considered = RegExp(r'^(?:failingDocumentId|consideredValues?)$');

bool _isEmpty(Object? value) => value == null || value is bool || (value is Iterable && value.isEmpty);

final _mysqlClass = RegExp('my_?sql|mariadb', caseSensitive: false);
final _mysqlCode = RegExp('^ER_[A-Z]');

/// The error of a MySQL or MariaDB driver: its number with its state, its code, or its class.
bool _isMysqlError(Map<Object?, Object?> error) {
  Object? field(String name) => error[name] ?? error['error.$name'];
  final code = field('code');
  if (code is String && code.startsWith(_mysqlCode)) return true;
  if (field('errno') is num && field('sqlState') is String) return true;
  return [error['name'], error['type']].any((it) => it is String && it.contains(_mysqlClass));
}

/// Whether the item is about an error of MySQL or MariaDB: what the app wrote beside it repeats the same statement.
bool _isMysqlItem(Map<String, Object?> data) {
  bool isOne(Object? value) => value is Map && _isMysqlError(value);
  final chain = _dig(data, const ['exception', 'values']);
  return [data, data['error'], data['err'], data['extra']].any(isOne) ||
      (chain is List &&
          chain.take(maxItems).any((value) {
            final frames = _dig(value, const ['stacktrace', 'frames']);
            return isOne(value) ||
                (frames is List &&
                    frames.reversed.take(maxItems).any((frame) {
                      return const ['filename', 'module'].any((name) {
                        final text = _dig(frame, [name]);
                        return text is String && text.contains(_mysqlClass);
                      });
                    }));
          }));
}

/// The redacted copy of a value, with the caps. An object that is inside itself becomes `[circular]`.
class _Walker {
  _Walker(this.policy, {this.log = false});

  final Policy policy;

  /// Whether the value is a log's data, in which the SDK's fields do not count towards the cap.
  final bool log;
  final Set<Object> _seen = Set.identity();
  int _objects = 0;

  /// [known] is what the item says of its texts.
  Object? walk(Object? v, int depth, [Known known = nothingKnown]) {
    if (v == null || v is bool || v is int) return v;
    if (v is double) return v.isFinite ? v : v.toString();
    if (v is String) return redactText(v, policy, known);
    if (v is Enum) return v.name;
    if (v is BigInt) return v.toString();
    if (depth >= maxDepth || ++_objects > _maxObjects) return '[…]';
    if (!_seen.add(v)) return '[circular]';
    try {
      return _container(v, depth, known);
    } catch (_) {
      return unreadable;
    } finally {
      _seen.remove(v);
    }
  }

  Object? _container(Object v, int depth, Known known) {
    if (v is DateTime) return v.toUtc().toIso8601String();
    if (v is Duration) return v.inMicroseconds / 1e6;
    if (v is Uri) return redactText(v.toString(), policy, known);
    if (v is TypedData) return '[${v.lengthInBytes} bytes]';
    if (v is Error || v is Exception) {
      return walk(
        plainError(
          v,
          (message) => message is Map || message is Iterable ? '${walk(message, depth + 1, known)}' : textOf(message),
        ),
        depth,
        known,
      );
    }
    if (v is Map) {
      final item = log && depth == 0;
      final kept = <String, Object?>{};
      var count = 0;
      // the SDK's come at the end of the log, after the app's
      for (final (key, value) in readEntries<Object?>(v, item ? maxFields * 2 : maxKeys)) {
        final name = textOf(key);
        final ours = item && (_logFields.contains(name) || name.startsWith('flag.'));
        if (!ours && ++count > maxKeys) continue;
        kept[name] = value;
      }
      final inside = (mysql: known.mysql || _isMysqlError(kept), query: known.query, gorm: known.gorm);
      final plain = (mysql: inside.mysql, query: false, gorm: known.gorm);
      final isQuery = known.query || hasQuery(kept);
      // the parameters of the query in the message are in the fields beside it
      final isWaiting = depth == 0 && waitsForParameters(kept['message'] ?? kept['msg']);
      final gorm = isGorm(kept);
      final out = <String, Object?>{};
      for (final MapEntry(key: name, :value) in kept.entries) {
        final isHidden =
            ((((isQuery || isWaiting) && isBind(name)) || (isWaiting && isListed(name, value))) && !_isEmpty(value)) ||
            _considered.hasMatch(name) ||
            policy.isSecretName(name, value);
        // only the query's own fields are read as one, and in an ORM's logger the message too
        final its = isQuery && isQueryField(name) ? (mysql: inside.mysql, query: true, gorm: gorm) : inside;
        // what a driver says in a piece of a query is read first, as in any text
        final piece = isQuery && name == 'where' && value is String
            ? _aroundSecrets(value, policy, (it) => hidePiece(hideDriverText(it, plain)))
            : value;
        // the name is the app's text as much as the value
        out[redactText(name, policy)] = isHidden ? redacted : walk(piece, depth + 1, its);
      }
      return out;
    }
    if (v is Iterable) {
      final out = <Object?>[];
      for (final item in v) {
        if (out.length >= maxItems) break;
        out.add(walk(item, depth + 1, known));
      }
      return out;
    }
    return redactText(textOf(v), policy, known);
  }
}
