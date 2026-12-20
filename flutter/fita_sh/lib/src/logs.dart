// The app's logs, with who the user is, the variants and the screen.

import 'config.dart';
import 'lane.dart';
import 'outbox.dart';
import 'redact.dart';
import 'safe.dart';
import 'scope.dart';
import 'text.dart';

/// The logs.
class Logs {
  /// In the logs queue, with the client's clock.
  Logs(this._config, this._outbox, this._lane, this._scope, this._now);

  final Config _config;
  final Outbox _outbox;
  final Lane _lane;
  final Scope _scope;
  final int Function() _now;

  /// A log at [level]. A [message] that is not text (`logging` accepts any object) becomes one, without what cannot
  /// go out. [origin] is the log it came from (`print`, `logging`).
  void write(String level, Object? message, Map<String, Object?>? fields, [String? origin]) {
    final priority = levels[level];
    if (priority == null || priority < _config.minLevel) return;
    _outbox.send(_lane, 'log', {
      ...readFields(fields),
      // from here down, it belongs to the SDK: it wins over an app field with the same name
      'service': _config.service,
      'env': _config.env,
      'release': ?_config.release,
      'screen': ?_scope.screen,
      'user_id': ?_scope.person?.id,
      ..._scope.flags,
      'dt': iso(_now()),
      'level': level,
      'message': cleanText(message, _config.policy),
      'logger': ?origin,
    }, priority);
  }
}
