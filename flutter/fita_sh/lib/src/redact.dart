// What does not leave the app (https://fita.sh/docs/sdk, "Privacy").
//
// Every log, error and event goes through here before entering the queue, after `beforeSend`. Two layers:
//
// - **always hidden**, with no option that releases it: password, secret, token, API key, private key, credential,
//   `authorization`, cookie and CSRF, by the field name; and, in any text, `Bearer …`, a JWT, the value of a URL
//   parameter with a secret's name (`?token=…`) and the one of a field of an object the app wrote there
//   (`object_text.dart`);
// - **hidden by default, your choice**: CPF, CNPJ, card and CVV, by the field name and by the format in any text
//   (a card that passes Luhn, a CPF and a CNPJ with the right check digits). `allow` releases an exact name, and
//   `patterns: false` turns off the search by format.
//
// The field name goes through the same search as the text. It is compared ignoring case, `-` and `_`. Size is
// capped: text up to 32,768 characters, 10 levels, 200 fields per object (in a log, not counting the ones the SDK
// itself puts in) and 100 items per list. The rules are the ones in `contract/redact.json`, which the tests read.

import 'dart:typed_data';

import 'errors.dart' show describe;
import 'object_text.dart';
import 'safe.dart';
import 'text.dart';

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

// The names that never go out: no option removes one of them.
const _always = [
  'senha', 'password', 'passwd', 'secret', 'token', 'apikey', 'privatekey', 'credential', //
  'authorization', 'cookie', 'csrf', 'xsrf',
];

// The names hidden by default, which the app can release with `allow`.
const _byDefault = ['cartao', 'card', 'cvv', 'cpf', 'cnpj'];

final _notName = RegExp('[^a-z0-9]');

// Runs of 11 to 19 digits, with a dot, hyphen, slash or space between them, that touch neither an ASCII letter nor
// a digit on either side: a hexadecimal id, the release's SHA or a UUID do not become a document. The cost: a CPF
// glued to letters ("CPF52998224725") is not found in the text (a field with a sensitive name is still hidden by
// its name). "_" does not count as a letter.
final _digitRun = RegExp(r'(^|[^0-9A-Za-z])([0-9](?:[ ./-]?[0-9]){10,18})(?![0-9A-Za-z])');

// The parameter of an address: after ?, &, ; or a space, or at the start of the text (a log writes "token=abc").
// The expression matches only the name and the equals sign, and the secret word is looked up in the name, in
// `_hideParams`. With the word inside it, an address with "key" repeated and without the equals sign made the
// search backtrack at every letter: 33 KB stopped the app for seconds.
final _param = RegExp(r'(?:^|[?&;\s])([A-Za-z0-9_-]*)=');
final _secretWord = RegExp('token|key|senha|secret|password|passwd|code|signature|sig|auth', caseSensitive: false);
final _paramValue = RegExp('[^&#\\s"\']*');

// `Bearer <token>`: 8 characters of token or more. What is only letters, and short, is a word ("Bearer
// authentication failed"), and stays.
final _bearer = RegExp(r'(^|[^A-Za-z0-9])([Bb][Ee][Aa][Rr][Ee][Rr][ \t]+)([A-Za-z0-9._~+/=-]{8,})');
final _bearerWord = RegExp('bearer', caseSensitive: false);
final _word = RegExp(r'^[A-Za-z]{1,19}\.?$');

// A bare JWT. What comes before it cannot be from its alphabet: without that, "eyJ" repeated would restart the
// search every three letters.
final _jwt = RegExp(r'(^|[^A-Za-z0-9_-])eyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*');

/// A field's name without case, hyphens or underscores.
String normalize(String name) => name.toLowerCase().replaceAll(_notName, '');

/// Whether the name (already normalized) is a credential's, which never goes out.
bool always(String normalized) => _always.any(normalized.contains);

/// The redaction policy: which names are secret, whether to look for documents in the text, and what `allow` tried
/// to release and could not.
class Policy {
  /// Builds the policy with the extra fields, the expressions, `allow` and the document search.
  Policy({
    List<String> fields = const [],
    List<RegExp> expressions = const [],
    List<String> allow = const [],
    this.patterns = true,
  }) : _added = [
         for (final f in fields)
           if (normalize(f).isNotEmpty) normalize(f),
       ],
       _expressions = List.of(expressions),
       _allowed = {
         for (final a in allow)
           if (normalize(a).isNotEmpty && !always(normalize(a))) normalize(a),
       },
       refused = List.unmodifiable([
         for (final a in allow)
           if (normalize(a).isNotEmpty && always(normalize(a))) a,
       ]);

  /// Whether to look for cards, CPF and CNPJ in the text.
  final bool patterns;

  /// The names in `allow` that are credentials, and for that reason were not released.
  final List<String> refused;

  final List<String> _added;
  final List<RegExp> _expressions;
  final Set<String> _allowed;

  /// Whether this field's value goes out as [redacted].
  bool isSecretName(String name) {
    final n = normalize(name);
    if (always(n)) return true;
    if (_allowed.contains(n)) return false;
    if (_byDefault.any(n.contains)) return true;
    if (_added.any(n.contains)) return true;
    for (final e in _expressions) {
      try {
        if (e.hasMatch(name)) return true;
      } catch (_) {
        // an expression of the app's that breaks hides nothing, and does not lose the item
      }
    }
    return false;
  }
}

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

final _anyDigit = RegExp('[0-9]');

/// The text without credentials (`Bearer`, a JWT, the field of an object written in the text and the parameter with
/// a secret's name), always, and without cards, CPF and CNPJ when the [policy] looks for them. The order matters: a
/// document replaced in the middle of a JWT would break it apart, and in `authorization:Bearer abc` the field and the
/// parameter only go up to the space.
String redactText(String value, Policy policy) {
  var out = value;
  if (out.length > maxString) out = '${cut(out, maxString)}…';
  if (out.contains(_bearerWord)) {
    out = out.replaceAllMapped(_bearer, (m) => _word.hasMatch(m[3]!) ? m[0]! : '${m[1]}${m[2]}$redacted');
  }
  if (out.contains('eyJ')) out = out.replaceAllMapped(_jwt, (m) => '${m[1]}$redacted');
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
  return out.contains('=') ? _hideParams(out) : out;
}

/// The text with the value of each parameter with a secret's name hidden.
String _hideParams(String text) {
  final out = StringBuffer();
  var from = 0;
  var at = 0;
  while (true) {
    final matches = _param.allMatches(text, at).iterator;
    Match? secret;
    while (secret == null && matches.moveNext()) {
      final found = matches.current;
      if (_secretWord.hasMatch(found.group(1)!) && !_alreadyHidden(text, found.end)) secret = found;
    }
    if (secret == null) break;
    out
      ..write(text.substring(from, secret.end))
      ..write(redacted);
    // the search starts again at the end of the value: the next one's separator is not part of it
    from = at = _paramValue.matchAsPrefix(text, secret.end)!.end;
  }
  return from == 0 ? text : (out..write(text.substring(from))).toString();
}

// The [redacted] that is the whole value, not the start of it.
final _hidden = RegExp(r'''\[redacted\](?=[,}\])"'\s&#]|$)''');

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
  final walked = _Walker(policy, log: type == 'log').walk(data, 0);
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

/// The redacted copy of a value, with the caps. An object that is inside itself becomes `[circular]`.
class _Walker {
  _Walker(this.policy, {this.log = false});

  final Policy policy;

  /// Whether the value is a log's data, in which the SDK's fields do not count towards the cap.
  final bool log;
  final Set<Object> _seen = Set.identity();

  Object? walk(Object? v, int depth) {
    if (v == null || v is bool || v is int) return v;
    if (v is double) return v.isFinite ? v : v.toString();
    if (v is String) return redactText(v, policy);
    if (v is Enum) return v.name;
    if (v is BigInt) return v.toString();
    if (depth >= maxDepth) return '[…]';
    if (!_seen.add(v)) return '[circular]';
    try {
      return _container(v, depth);
    } catch (_) {
      return unreadable;
    } finally {
      _seen.remove(v);
    }
  }

  Object? _container(Object v, int depth) {
    if (v is DateTime) return v.toUtc().toIso8601String();
    if (v is Duration) return v.inMicroseconds / 1e6;
    if (v is Uri) return redactText(v.toString(), policy);
    if (v is TypedData) return '[${v.lengthInBytes} bytes]';
    if (v is Error || v is Exception) {
      final d = describe(
        v,
        (message) => message is Map || message is Iterable ? '${walk(message, depth + 1)}' : textOf(message),
      );
      return walk(<String, Object?>{'name': d.type, 'message': d.value}, depth);
    }
    if (v is Map) {
      final item = log && depth == 0;
      final out = <String, Object?>{};
      var count = 0;
      // the SDK's come at the end of the log, after the app's
      for (final (key, value) in readEntries<Object?>(v, item ? maxFields * 2 : maxKeys)) {
        final name = textOf(key);
        final ours = item && (_logFields.contains(name) || name.startsWith('flag.'));
        if (!ours && ++count > maxKeys) continue;
        // the name is the app's text as much as the value
        out[redactText(name, policy)] = policy.isSecretName(name) ? redacted : walk(value, depth + 1);
      }
      return out;
    }
    if (v is Iterable) {
      final out = <Object?>[];
      for (final item in v) {
        if (out.length >= maxItems) break;
        out.add(walk(item, depth + 1));
      }
      return out;
    }
    return redactText(textOf(v), policy);
  }
}
