// The error in Sentry's format, which Fita's ingestion reads (`POST /api/<n>/envelope/`): the type and the
// message of each one, the chain of causes and the envelope. The chain goes from the deepest cause to the error
// the app saw, which comes last; the errors inside one that gathers several come right before it. The stacks are in
// `stack.dart`, and what is read from each error, in `error_details.dart`.

import 'error_details.dart';
import 'safe.dart';
import 'stack.dart';
import 'text.dart';

/// The cap of the chain of causes (the ones closest to the app's error).
const maxCauses = 5;

/// The cap of the chain and the errors inside its links, together.
const maxValues = 10;

/// The error's chain, from the deepest cause up to it, in Sentry's `exception.values` format, with the ones closest
/// to the app's error. [stack] is the stack of the app's error; the others carry the one they kept, if they did. The
/// images of the stacks go into [used], without repeating.
List<Map<String, Object?>> exceptionValues(
  Object? error,
  StackTrace? stack, {
  List<Map<String, Object?>>? used,
  Writer write = textOf,
}) {
  final chain = <Map<String, Object?>>[];
  final seen = Set<Object>.identity();

  void put(Object? error, StackTrace? trace) {
    chain.add(_value(error, trace, write));
    if (used == null) return;
    for (final image in images(trace)) {
      if (!used.any((u) => u['image_addr'] == image['image_addr'])) used.add(image);
    }
  }

  // adds one error, without repeating; returns it out of its wrapper
  Object? add(Object? raw, StackTrace? given) {
    if (chain.length >= maxValues) return null;
    if (raw == null) {
      put(null, given);
      return null;
    }
    final (error, kept) = unwrap(raw, given);
    if (!seen.add(error)) return null;
    put(error, kept ?? stackOf(error));
    return error;
  }

  var current = add(error, stack);
  for (var depth = 1; current != null; depth++) {
    for (final inner in innerErrors(current)) {
      add(inner, null);
    }
    final cause = depth < maxCauses ? causeOf(current) : null;
    current = cause == null ? null : add(cause, null);
  }
  return chain.reversed.toList();
}

Map<String, Object?> _value(Object? error, StackTrace? stack, Writer write) {
  final (:type, :value) = describe(error, write);
  final f = frames(stack);
  return {
    'type': type,
    'value': value,
    if (f.isNotEmpty) 'stacktrace': {'frames': f},
  };
}

/// Sentry's envelope with one event: the header, the item's header and the event, one per line. `length` is the
/// number of bytes of the event in UTF-8.
List<int> envelope(Map<String, Object?> event, Map<String, Object?> sdk, String sentAt) {
  final body = encodeJson(event);
  final header = encodeJson({'event_id': event['event_id'], 'sent_at': sentAt, 'sdk': sdk});
  final item = encodeJson({'type': 'event', 'length': body.length});
  return [...header, 10, ...item, 10, ...body, 10];
}
