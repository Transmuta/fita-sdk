// Who the user is, as the app says it in `identify`, and the two things made of it (`contract/person.json`): what
// decides a flag, and what is kept in Analytics. The properties only decide flags; the ones the app names in
// `keepProperties` are also kept, because a free field can hold what nobody meant to store.

import 'dart:convert';

import 'safe.dart';
import 'text.dart';

/// The user from `identify`.
typedef Person = ({String id, String? email, String? company, Map<String, Object> properties});

// what an app where nobody signed in writes by accident (`'${user?.id}'`)
const _nobody = {'', 'undefined', 'null', 'NaN'};

/// The user's id as text, or `null` for nobody: a visitor who is not signed in must not become a user called "null",
/// nor an object without a text of its own one called "Instance of 'User'".
String? personId(Object? id) {
  // the text of a list, a map or a function is never who someone is
  if (id is Map || id is Iterable || id is Record || id is Function) return null;
  // 7.0 is the same user as 7
  final value = id is double && id.isFinite && id == id.truncateToDouble() ? id.toInt() : id;
  final text = attempt(() => '$value', '');
  return _nobody.contains(text.trim()) || text.startsWith("Instance of '") ? null : cut(text, 128);
}

/// The [properties] that are a text, a number or a boolean; the others, and what cannot be read, are left out.
Map<String, Object> readProperties(Map<String, Object?>? properties) => {
  for (final MapEntry(key: name, :value) in readFields(properties).entries)
    if (value is bool || (value is num && value.isFinite) || (value is String && value != unreadable)) name: value!,
};

/// What a flag is decided with, for the user [id] on this [device].
Map<String, Object?> contextOf(String id, Person? person, String device) => {
  'id': id,
  'email': ?firstText([person?.email]),
  'company': ?firstText([person?.company]),
  if (person != null && person.properties.isNotEmpty) 'properties': person.properties,
  'device': device,
};

/// The `traits` of the identify event: the properties, only those in [keep].
Map<String, Object?> keptTraits(Person person, List<String> keep) {
  final kept = {for (final name in keep) name: ?person.properties[name]};
  return {'email': ?person.email, 'company': ?person.company, if (kept.isNotEmpty) 'properties': kept};
}

/// Whether the two have the same flags.
bool sameFlags(Person? a, Person? b) {
  String text(Person? p) => p == null ? '' : jsonEncode(contextOf(p.id, p, ''));
  return text(a) == text(b);
}
