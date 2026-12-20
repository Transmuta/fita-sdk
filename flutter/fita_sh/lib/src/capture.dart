// The errors, in Sentry's format: the event, with the chain, the images, the user and the screen.

import 'client.dart' show sdkInfo;
import 'config.dart';
import 'errors.dart';
import 'ids.dart';
import 'lane.dart';
import 'outbox.dart';
import 'redact.dart';
import 'safe.dart';
import 'scope.dart';
import 'text.dart';

/// The errors.
class Capture {
  /// In the errors queue, with the client's clock.
  Capture(this._config, this._outbox, this._lane, this._scope, this._now);

  final Config _config;
  final Outbox _outbox;
  final Lane _lane;
  final Scope _scope;
  final int Function() _now;

  /// Sends the error and returns the event's id. [mechanism] says who caught it; [handled], whether the app handled it.
  String send(
    Object error,
    StackTrace? stack, {
    Map<String, Object?>? fields,
    required bool handled,
    required String mechanism,
  }) {
    final id = hex(16);
    final images = <Map<String, Object?>>[];
    final values = exceptionValues(error, stack, used: images, write: (v) => cleanText(v, _config.policy));
    values.last['mechanism'] = {'type': mechanism, 'handled': handled};
    final person = _scope.person;
    _outbox.send(
      _lane,
      'error',
      {
        'event_id': id,
        'timestamp': _now() / 1000.0,
        'platform': 'dart',
        'level': 'error',
        'environment': _config.env,
        'exception': {'values': values},
        'tags': _scope.tags,
        'extra': readFields(fields),
        'contexts': _config.device.contexts,
        'sdk': sdkInfo,
        if (images.isNotEmpty) 'debug_meta': {'images': images},
        'release': ?_config.release,
        if (person != null) 'user': {'id': person.id},
      },
      levels['error']!,
      (clean) => envelope(clean, sdkInfo, iso(_now())),
    );
    return id;
  }
}
