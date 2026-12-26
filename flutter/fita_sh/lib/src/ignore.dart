// `ignoreErrors` (`contract/ignore_errors.json`): errors that never go to Fita, by their type or message.

import 'safe.dart';

/// Whether an error of this [type] and [message] is one the app chose not to send. A text matches when it appears,
/// with the same case, in the message or in `Type: message`; an expression, when it finds itself in either. An empty
/// text matches nothing: it would ignore every error.
bool isIgnored(List<Pattern> patterns, String type, String message) {
  if (patterns.isEmpty) return false;
  final texts = [message, '$type: $message'];
  return patterns.any((p) => p != '' && texts.any((text) => attempt(() => text.contains(p), false)));
}
