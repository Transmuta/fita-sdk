// The errors, in Sentry's format: the event, with the chain, the images, the user and the screen. Each one goes only
// once, even when the app sends it and throws it again.

import 'client.dart' show sdkInfo;
import 'config.dart';
import 'error_details.dart';
import 'errors.dart';
import 'ids.dart';
import 'ignore.dart';
import 'lane.dart';
import 'outbox.dart';
import 'redact.dart';
import 'safe.dart';
import 'scope.dart';
import 'text.dart';

const _thrownAgain = Duration(seconds: 10);

/// The errors.
class Capture {
  /// In the errors queue, with the client's clock.
  Capture(this._config, this._outbox, this._lane, this._scope, this._now);

  final Config _config;
  final Outbox _outbox;
  final Lane _lane;
  final Scope _scope;
  final int Function() _now;

  /// An error is on its way to Fita, already without what never leaves the app.
  void Function(Map<String, Object?> event) onSent = (_) {};
  final _sent = Expando<({String id, int at})>();

  /// Sends the error and returns the event's id, or `null` for one the app ignores. [mechanism] says who caught it;
  /// [handled], whether the app handled it.
  String? send(
    Object? error,
    StackTrace? stack, {
    Map<String, Object?>? fields,
    required bool handled,
    required String mechanism,
  }) {
    final before = _before(error, handled: handled);
    if (before != null) return before;
    final images = <Map<String, Object?>>[];
    final values = exceptionValues(error, stack, used: images, write: (v) => cleanText(v, _config.policy));
    if (isIgnored(_config.options.ignoreErrors, '${values.last['type']}', '${values.last['value']}')) return null;
    final id = hex(16);
    _remember(error, id);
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
        'extra': {...errorDetails(error), ...readFields(fields)},
        'contexts': _config.device.contexts,
        'sdk': sdkInfo,
        if (images.isNotEmpty) 'debug_meta': {'images': images},
        'release': ?_config.release,
        if (person != null) 'user': {'id': person.id},
      },
      levels['error']!,
      (clean) {
        onSent(clean);
        return envelope(clean, sdkInfo, iso(_now()));
      },
    );
    return id;
  }

  // An exception can be a constant, the same object every time it is thrown: only one that comes back unhandled right
  // after the app sent it is the same error. An Error is never a constant.
  String? _before(Object? error, {required bool handled}) {
    if (error == null) return null;
    final (inner, _) = unwrap(error, null);
    final known = attempt(() => _sent[inner], null);
    if (known == null || inner is Error) return known?.id;
    return !handled && _now() - known.at <= _thrownAgain.inMilliseconds ? known.id : null;
  }

  // a text or a number thrown in place of an error has no identity, and always goes
  void _remember(Object? error, String id) {
    if (error == null) return;
    attempt(() => _sent[unwrap(error, null).$1] = (id: id, at: _now()), null);
  }
}
