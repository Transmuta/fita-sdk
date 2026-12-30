// The app's logs, with who the user is, the variants and the screen, up to the burst cap.

import 'burst.dart';
import 'config.dart';
import 'guard.dart';
import 'lane.dart';
import 'log_line.dart';
import 'outbox.dart';
import 'redact.dart';
import 'safe.dart';
import 'scope.dart';
import 'text.dart';

/// The logs.
class Logs {
  /// In the logs queue, with the client's clock.
  Logs(this._config, this._outbox, this._lane, this._scope, this._guard, this._now)
    : _burst = Burst(_config.burst.max, _config.burst.period.inMilliseconds);

  final Config _config;
  final Outbox _outbox;
  final Lane _lane;
  final Scope _scope;
  final Guard _guard;
  final int Function() _now;
  final Burst _burst;

  /// A log at [level]. A [message] that is not text (`logging` accepts any object) becomes one, without what cannot
  /// go out. The [fields] can be an error, which goes as `error`. [origin] is the log it came from (`print`,
  /// `logging`).
  void write(String level, Object? message, Object? fields, [String? origin]) {
    final priority = levels[level];
    if (priority == null || priority < _config.minLevel) return;
    final now = _now();
    final (:keep, :dropped) = _burst.admit(now, high: priority >= levels['warn']!);
    _sayDropped(dropped, now);
    if (keep) {
      _send(level, message, readFields(fields), now, origin);
    } else {
      _guard.warn('burst', 'more than ${_config.burst.max} logs in a burst: the ones over it are dropped.');
    }
  }

  /// A line the app printed: the text or, when it is a JSON object, the log written in it.
  void line(String text, String origin) {
    final read = readLogLine(text, 'info');
    write(read?.level ?? 'info', read?.message ?? text, read?.fields, origin);
  }

  /// Says what the burst cap dropped so far.
  void sayDropped() => _sayDropped(_burst.drain(), _now());

  void _sayDropped(int count, int now) {
    if (count > 0) _send('warn', burstMessage(count), {'fita.dropped': count}, now);
  }

  void _send(String level, Object? message, Map<String, Object?> fields, int now, [String? origin]) {
    _outbox.send(_lane, 'log', {
      ...fields,
      // from here down, it belongs to the SDK: it wins over an app field with the same name
      'service': _config.service,
      'env': _config.env,
      'release': ?_config.release,
      'screen': ?_scope.screen,
      'user_id': ?_scope.person?.id,
      ..._scope.flags,
      'dt': iso(now),
      'level': level,
      'message': cleanText(message, _config.policy),
      'logger': ?origin,
    }, levels[level]!);
  }
}
