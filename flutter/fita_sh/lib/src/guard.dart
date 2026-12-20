// What keeps an SDK error from reaching the app: every public call runs inside `call`, and what went wrong
// becomes a warning on the console, at most one per minute for each topic.

import 'device.dart';
import 'safe.dart';

/// The app's protection, and the SDK's warnings.
class Guard {
  /// Writes to the console of a [Device], with the client's clock (in ms).
  Guard(this._device, this._now);

  final Device _device;
  final int Function() _now;
  final Map<String, int> _warned = {};
  bool _inside = false;

  /// Runs [body]; if it throws, warns and returns [fallback]. From inside another SDK call, it does not even run: a
  /// `beforeSend` or a `toString` of the app that called the SDK would become a loop.
  T call<T>(String name, T fallback, T Function() body) {
    if (_inside) return fallback;
    _inside = true;
    try {
      return body();
    } catch (e) {
      _failed(name, e);
      return fallback;
    } finally {
      _inside = false;
    }
  }

  /// The same for what waits (`flush`, `close`): the error can come after the first await.
  Future<T> later<T>(String name, T fallback, Future<T> Function() body) async {
    try {
      return await body();
    } catch (e) {
      _failed(name, e);
      return fallback;
    }
  }

  void _failed(String name, Object error) =>
      warn('internal:$name', 'internal error in $name, the app carries on: ${typeName(error)}');

  /// A warning on the console, at most one per minute for each topic.
  void warn(String topic, String message) {
    final now = _now();
    final last = _warned[topic];
    if (last != null && now - last < 60000 && now >= last) return;
    _warned[topic] = now;
    print(message);
  }

  /// A line on the console, with no limit: what is not sent in `development`, and the secret key in the code.
  void print(String message) => attempt(() => _device.print('[fita] $message'), null);
}
