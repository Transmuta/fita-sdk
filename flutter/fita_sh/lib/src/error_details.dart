// What is known of an error besides its stack: its message, the errors inside it, what caused it, and the code and
// names that the system, a plugin or a database driver put on it (`contract/error_details.json`).
//
// Dart has no standard type for most of this, and the SDK depends on no package: a field is looked up by its name,
// and an error without it answers with a NoSuchMethodError, which `attempt` swallows. It works in an obfuscated app
// too, where every use of a name changes along with it.

// ignore_for_file: avoid_dynamic_calls (the fields are looked up by name)

import 'dart:async';
import 'dart:io';

import 'redact.dart' show redacted;
import 'safe.dart';
import 'stack.dart';
import 'text.dart';

/// How a value of the app becomes text. `captureError` passes one that redacts the fields of a map first.
typedef Writer = String Function(Object? value);

const _maxErrors = 10;
const _maxText = 200;

// the type of Dart's Exception('x'), which is private (and changes its name in an obfuscated app)
final _plainException = Exception().runtimeType;

/// Whether [value] is an error, and not something else the app threw or put in a field.
bool isError(Object? value) => value is Error || value is Exception;

/// The error inside an `AsyncError`, which only carries it from one place to another, with the stack it had there.
(Object, StackTrace?) unwrap(Object error, StackTrace? stack) {
  var (inner, trace) = (error, stack);
  for (var i = 0; i < _maxErrors && inner is AsyncError; i++) {
    (inner, trace) = (inner.error, inner.stackTrace);
  }
  return (inner, trace);
}

/// The type (`StateError`, `GatewayError`) and the message of [error], as Fita shows them. The message of Dart's own
/// errors goes out without the `toString` prefix (`StateError('x')` is `x`, not `Bad state: x`), the way Sentry and
/// the browser show it.
({String type, String value}) describe(Object? error, [Writer write = textOf]) {
  if (error == null) return (type: 'Error', value: 'No error was given (null)');
  final text = _message(error, write);
  // its parameters are the types of the futures, and say nothing of what broke
  final type = error is ParallelWaitError ? 'ParallelWaitError' : typeName(error, 'Error');
  return (type: type, value: text.isEmpty ? _innerMessages(error, write) : text);
}

String _message(Object error, Writer write) {
  String message(Object? Function() read) {
    final m = attempt(read, null);
    return m == null ? '' : write(m);
  }

  String orWhole(String message) => message.isEmpty ? write(error) : message;

  return switch (error) {
    // its own text is only the first of the errors inside
    ParallelWaitError() => '',
    StateError() => message(() => error.message),
    UnsupportedError() => message(() => error.message),
    FormatException() => message(() => error.message),
    ArgumentError() => orWhole(message(() => error.message)),
    AssertionError() => orWhole(message(() => error.message)),
    // the address goes apart, and the port changes with each connection
    SocketException() => orWhole(
      [message(() => error.message), message(() => error.osError?.message)].where((t) => t.isNotEmpty).join(': '),
    ),
    _ when attempt(() => error.runtimeType == _plainException, false) => message(
      () => (error as dynamic).message ?? 'Exception',
    ),
    _ when isError(error) && _keepsMoreInText(error) => orWhole(_ownMessage(error, write)),
    _ => write(error),
  };
}

// Does the error keep apart what its text would show whole? A PlatformException's `details` may hold anything, a
// driver's `detail` and statement hold the row's values, and an HTTP client's `uri`, the path and the query.
bool _keepsMoreInText(Object error) {
  final e = error as dynamic;
  return _has(() => e.details) || _has(() => e.detail) || _has(() => e.causingStatement) || _field(() => e.uri) is Uri;
}

bool _has(Object? Function() read) => attempt(() {
  read();
  return true;
}, false);

Object? _field(Object? Function() read) => attempt(read, null);

String _ownMessage(Object error, Writer write) {
  final e = error as dynamic;
  final text = [
    for (final part in [_field(() => e.message), _field(() => e.explanation)])
      if (part is String && part.isNotEmpty) write(part),
  ].join(', ');
  if (text.isNotEmpty) return text;
  final code = _detail(_field(() => e.code));
  if (code != null) return '$code';
  // an error of the app's own, with nothing but its text: it stays, without what it keeps apart
  var whole = write(error);
  for (final part in [_field(() => e.details), _field(() => e.detail), _field(() => e.uri)]) {
    final hidden = part == null ? '' : textOf(part);
    if (hidden.length > 3) whole = whole.replaceAll(hidden, redacted);
  }
  return whole;
}

/// What caused [error]: the `cause` field, the custom in Dart, or the error another one was made from (`error`, in
/// Dio).
Object? causeOf(Object error) {
  final cause = _field(() => (error as dynamic).cause);
  if (cause != null) return cause;
  final inner = _field(() => (error as dynamic).error);
  return isError(inner) ? inner : null;
}

/// The errors inside one that gathers several: `Future.wait`'s record and list (`ParallelWaitError`), or an app's
/// error with a list of them in `errors`.
List<Object> innerErrors(Object error) {
  if (!isError(error)) return const [];
  final all = _field(() => (error as dynamic).errors);
  final list = error is ParallelWaitError ? _futures(all) : all;
  if (list is! List) return const [];
  // another package's `errors` can be a list of anything (a validation's issues): only real errors count
  return attempt(
    () => [
      for (final inner in list.take(_maxErrors))
        if (inner != null && (isError(inner) || inner is AsyncError)) inner as Object,
    ],
    const [],
  );
}

// `(a, b).wait` gives the errors in a record of the same shape, which cannot be walked: up to the 9 that `wait` takes
Object? _futures(Object? errors) => switch (errors) {
  (final a, final b) => [a, b],
  (final a, final b, final c) => [a, b, c],
  (final a, final b, final c, final d) => [a, b, c, d],
  (final a, final b, final c, final d, final e) => [a, b, c, d, e],
  (final a, final b, final c, final d, final e, final f) => [a, b, c, d, e, f],
  (final a, final b, final c, final d, final e, final f, final g) => [a, b, c, d, e, f, g],
  (final a, final b, final c, final d, final e, final f, final g, final h) => [a, b, c, d, e, f, g, h],
  (final a, final b, final c, final d, final e, final f, final g, final h, final i) => [a, b, c, d, e, f, g, h, i],
  _ => errors,
};

String _innerMessages(Object error, Writer write) => {
  for (final inner in innerErrors(error)) describe(unwrap(inner, null).$1, write).value,
}.where((text) => text.isNotEmpty).take(3).join('; ');

// The closed list, with where each name is, the most exact first (on a desktop, sqflite's `code` is always
// `sqlite_error`), in what an app in Dart uses: dart:io, PlatformException, sqflite, sqlite3,
// postgres, http and Dio. Never everything on the error.
final _names = <String, List<Object? Function(dynamic e)>>{
  'code': [(e) => e.getResultCode(), (e) => e.extendedResultCode, (e) => e.code],
  'errno': [(e) => e.errno, (e) => e.osError.errorCode, (e) => (e as OSError).errorCode],
  'syscall': [(e) => e.syscall],
  'hostname': [(e) => e.hostname, (e) => e.uri.host],
  'address': [(e) => e.address, (e) => e.address.address],
  // dart:io gives the device's own port, which changes with each connection, and not the server's
  'port': [(e) => e is SocketException ? null : e.port],
  'status': [(e) => e.status],
  'statusCode': [(e) => e.statusCode, (e) => e.response.statusCode],
  'severity': [(e) => e.severity],
  'sqlState': [(e) => e.sqlState],
  'schema': [(e) => e.schema, (e) => e.schemaName],
  'table': [(e) => e.table, (e) => e.tableName],
  'column': [(e) => e.column, (e) => e.columnName],
  'constraint': [(e) => e.constraint, (e) => e.constraintName],
};

/// The closed list of names, in the contract's order.
final detailNames = List<String>.unmodifiable(_names.keys);

// only what is a text or a number
Object? _detail(Object? value) => switch (value) {
  final String text when text.isNotEmpty => cut(text, _maxText),
  final num number when number.isFinite => number,
  final Enum option => option.name,
  _ => null,
};

Map<String, Object> _ownDetails(Object error) => {
  for (final MapEntry(key: name, value: places) in _names.entries)
    name: ?places.map((read) => _detail(_field(() => read(error)))).nonNulls.firstOrNull,
};

/// The details of [error] and of what caused it, as `error.<name>`: the closest to the error the app saw wins.
Map<String, Object?> errorDetails(Object? error) {
  final out = <String, Object?>{};
  final seen = Set<Object>.identity();
  final waiting = <Object?>[error];
  while (waiting.isNotEmpty && seen.length < _maxErrors) {
    final next = waiting.removeAt(0);
    if (next == null) continue;
    final (current, _) = unwrap(next, null);
    if (!seen.add(current)) continue;
    for (final MapEntry(key: name, :value) in _ownDetails(current).entries) {
      out.putIfAbsent('error.$name', () => value);
    }
    waiting
      ..addAll(innerErrors(current))
      ..add(causeOf(current));
  }
  return out;
}

/// The stack Dart kept in the error (only Errors keep one, when they are thrown).
StackTrace? stackOf(Object error) => error is Error ? attempt(() => error.stackTrace, null) : null;

/// An error as a field: what it is, its stack, its details, what caused it and the errors inside.
Map<String, Object?> plainError(Object error, Writer write) {
  final (inner, stack) = unwrap(error, null);
  if (!isError(inner)) return {'message': write(inner), 'stack': ?stackText(stack)};
  final (:type, :value) = describe(inner, write);
  final errors = innerErrors(inner);
  return {
    'name': type,
    'message': value,
    'stack': ?stackText(stack ?? stackOf(inner)),
    ..._ownDetails(inner),
    'cause': ?causeOf(inner),
    if (errors.isNotEmpty) 'errors': errors,
  };
}
