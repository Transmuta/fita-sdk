// The Analytics events, all of them with the device, the visit and the user. Without consent, none goes out.

import 'config.dart';
import 'lane.dart';
import 'outbox.dart';
import 'person.dart';
import 'safe.dart';
import 'scope.dart';
import 'text.dart';
import 'visit.dart';

// The priority in a full queue: the exposure, which Fita gets again the next day, goes before the rest.
const _exposure = 1;
const _normal = 2;

/// The events.
class Analytics {
  /// In the events queue, with the client's clock.
  Analytics(this._config, this._outbox, this._lane, this._scope, this._visit, this._now);

  final Config _config;
  final Outbox _outbox;
  final Lane _lane;
  final Scope _scope;
  final Visit _visit;
  final int Function() _now;
  String? _lastScreen;

  /// The user identified themselves.
  void identify(Person person) =>
      _send({'type': 'identify', 'traits': keptTraits(person, _config.keepProperties)}, _normal);

  /// An event of the app's own.
  void track(String event, Map<String, Object?>? properties) =>
      _send({'type': 'event', 'name': cut(event, 200), 'properties': readFields(properties)}, _normal);

  /// The app's launch: [startMs] is the startup time, when it is known.
  void appOpen({required bool cold, int? startMs}) => _send({
    'type': 'event',
    'name': 'app.open',
    'properties': {'cold': cold, 'start_ms': ?startMs},
  }, _normal);

  /// The screen that appeared. The same one again, right after, does not count twice.
  void screen(String path) {
    if (path == _lastScreen) return;
    _lastScreen = path;
    _send({'type': 'pageview', 'path': path}, _normal);
  }

  /// The next screen counts, even if it is the one from before: another visit started, or consent came just now.
  void forgetScreen() => _lastScreen = null;

  /// The user saw the [variant] of this [flag].
  void exposure(String flag, String variant) =>
      _send({'type': 'exposure', 'flag': flag, 'variant': variant}, _exposure);

  void _send(Map<String, Object?> data, int priority) {
    if (!_visit.consented) return;
    _visit.touch();
    _outbox.send(_lane, 'event', {
      ...data,
      'person_id': ?_scope.person?.id,
      'visitor_id': _visit.visitorId,
      'session_id': _visit.sessionId,
      'env': _config.env,
      'dt': iso(_now()),
      'device': 'app',
      // an event that is not a screen carries the current one
      'path': ?(data['path'] ?? _scope.screen),
    }, priority);
  }
}
