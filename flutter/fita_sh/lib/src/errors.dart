// The error in Sentry's format, which Fita's ingestion reads (`POST /api/<n>/envelope/`): the type and the
// message of each one, the chain of causes and the envelope. The chain goes from the deepest cause to the error
// the app saw, which comes last. The stacks are in `stack.dart`.

import 'safe.dart';
import 'stack.dart';
import 'text.dart';

/// The cap of the chain of causes (the ones closest to the app's error).
const maxCauses = 5;

/// How a value of the app becomes text. `captureError` passes one that redacts the fields of a map first.
typedef Writer = String Function(Object? value);

// the type of Dart's Exception('x'), which is private (and changes its name in an obfuscated app)
final _plainException = Exception().runtimeType;

/// The type (`StateError`, `GatewayError`) and the message of [error], as Fita shows them. The message of Dart's
/// own errors goes out without the `toString` prefix (`StateError('x')` is `x`, not `Bad state: x`), the way
/// Sentry and the browser show it.
({String type, String value}) describe(Object error, [Writer write = textOf]) {
  String message(Object? Function() read) {
    final m = attempt(read, null);
    return m == null ? '' : write(m);
  }

  String orWhole(String message) => message.isEmpty ? write(error) : message;

  final value = switch (error) {
    StateError() => message(() => error.message),
    UnsupportedError() => message(() => error.message),
    FormatException() => message(() => error.message),
    ArgumentError() => orWhole(message(() => error.message)),
    AssertionError() => orWhole(message(() => error.message)),
    _ when attempt(() => error.runtimeType == _plainException, false) => message(
      // ignore: avoid_dynamic_calls (the class is private: only this way can the message, maybe a map, be read)
      () => (error as dynamic).message ?? 'Exception',
    ),
    _ => write(error),
  };
  return (type: typeName(error, 'Error'), value: value);
}

// the cause: the `cause` field, the custom in Dart, which has no standard type for it
Object? _causeOf(Object error) => attempt(
  // ignore: avoid_dynamic_calls (an error without the field throws a NoSuchMethodError, and has no cause)
  () => (error as dynamic).cause as Object?,
  null,
);

// the stack Dart kept in the error (only Errors keep one, when they are thrown)
StackTrace? _stackOf(Object error) => error is Error ? attempt(() => error.stackTrace, null) : null;

/// The error's chain, from the deepest cause up to it, in Sentry's `exception.values` format, with at most
/// [maxCauses] (the ones closest to the app's error). [stack] is the stack of the app's error; the causes carry the
/// one they kept, if they did. The images of the stacks go into [used], without repeating.
List<Map<String, Object?>> exceptionValues(
  Object error,
  StackTrace? stack, {
  List<Map<String, Object?>>? used,
  Writer write = textOf,
}) {
  final chain = <Map<String, Object?>>[];
  final seen = Set<Object>.identity();
  Object? current = error;
  var trace = stack ?? _stackOf(error);
  while (current != null && chain.length < maxCauses && seen.add(current)) {
    final d = describe(current, write);
    final f = frames(trace);
    chain.add({
      'type': d.type,
      'value': d.value,
      if (f.isNotEmpty) 'stacktrace': {'frames': f},
    });
    if (used != null) {
      for (final image in images(trace)) {
        if (!used.any((u) => u['image_addr'] == image['image_addr'])) used.add(image);
      }
    }
    current = _causeOf(current);
    trace = current == null ? null : _stackOf(current);
  }
  return chain.reversed.toList();
}

/// Sentry's envelope with one event: the header, the item's header and the event, one per line. `length` is the
/// number of bytes of the event in UTF-8.
List<int> envelope(Map<String, Object?> event, Map<String, Object?> sdk, String sentAt) {
  final body = encodeJson(event);
  final header = encodeJson({'event_id': event['event_id'], 'sent_at': sentAt, 'sdk': sdk});
  final item = encodeJson({'type': 'event', 'length': body.length});
  return [...header, 10, ...item, 10, ...body, 10];
}
