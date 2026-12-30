// Reading what belongs to the app without breaking on it. `toString`, `runtimeType`, a field of an error and a
// custom map are the app's code, and can throw when the SDK reads them. Whoever reads through here loses only the
// value that cannot be read, and never the whole item nor the app's call.

/// What takes the place of a value that cannot be read.
const unreadable = '[unreadable]';

/// How many fields are read from the map the app passed: far above the 200 that redaction lets through, only so
/// that an endless map does not stop the app.
const maxFields = 10000;

/// The result of [read], or [otherwise] if it throws.
T attempt<T>(T Function() read, T otherwise) {
  try {
    return read();
  } catch (_) {
    return otherwise;
  }
}

/// The name of the type of [value], or [otherwise] if the app replaced `runtimeType` with one that throws.
String typeName(Object? value, [String otherwise = '?']) {
  final name = attempt(() => '${value.runtimeType}', '');
  return name.isEmpty ? otherwise : name;
}

/// The `toString` of [value], or the name of the type (`<Order>`) if it throws.
String textOf(Object? value) {
  try {
    return '$value';
  } catch (_) {
    return '<${typeName(value)}>';
  }
}

/// The fields of [map], up to [max]. A value that throws when read becomes [unreadable], and the others stay. Only a
/// map of which not even the first name can be read throws.
List<(K, Object?)> readEntries<K>(Map<K, Object?> map, int max) {
  try {
    return [for (final e in map.entries.take(max)) (e.key, e.value)];
  } catch (_) {
    // one of them cannot be read: again, one at a time, so that only that one disappears
    final names = <K>[];
    try {
      for (final name in map.keys.take(max)) {
        names.add(name);
      }
    } catch (_) {
      if (names.isEmpty) rethrow;
    }
    return [for (final name in names) (name, attempt(() => map[name], unreadable))];
  }
}

/// A shallow copy of the fields the app passed, which the SDK can add to without touching the app's map. What is not
/// a map is the error of a `catch` given in place of the fields, and goes as `error`.
Map<String, Object?> readFields(Object? fields) {
  if (fields == null) return {};
  if (fields is! Map) return {'error': fields};
  final entries = attempt<List<(Object?, Object?)>>(() => readEntries(fields, maxFields), const []);
  return {for (final (name, value) in entries) textOf(name): value};
}
