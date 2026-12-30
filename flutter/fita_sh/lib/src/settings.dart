// What Fita wants from the app besides logs, errors and events: the device's traces and the session recording
// (`GET /v1/app?key=<public>`), chosen there without a new version of the app in the store. The answer is good for 5
// minutes, also across launches; past that, the next span or the app coming back to the screen asks again, and the last
// answer of this run applies meanwhile. Without any answer, nothing is sent: the request is tried again, more and more
// slowly.

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'config.dart';
import 'guard.dart';
import 'safe.dart';
import 'store.dart';
import 'transport.dart';

const _file = 'app';
// what is read from the answer, and saved
const _parts = ['traces', 'replay'];
const _fresh = Duration(minutes: 5);
const _wait = Duration(seconds: 10);
const _longestBackoff = 60;
const _maxAnswer = 64 * 1024;

/// The fraction of the traces in Fita's answer. What cannot be read counts as off.
double readRate(Object? body) {
  final traces = body is Map ? body['traces'] : null;
  final rate = traces is Map ? traces['sample_rate'] : null;
  return rate is num && rate >= 0 && rate <= 1 ? rate.toDouble() : 0;
}

/// Someone who depends on Fita's answer.
abstract interface class SettingsListener {
  /// Whether the answer is still of use: without consent, nobody asks.
  bool get isWanted;

  /// Fita answered, now or up to 5 minutes ago in another launch. What is missing is off.
  void answered(Map<Object?, Object?> answer);

  /// Fita refused the key or does not know the question: it is no use asking again in this run.
  void refused();
}

/// Asks Fita.
class Settings {
  /// With the parts of the client.
  Settings(this._config, this._store, this._transport, this._guard, this._now);

  final Config _config;
  final Store _store;
  final Transport _transport;
  final Guard _guard;
  final int Function() _now;
  final List<SettingsListener> _listeners = [];

  Map<Object?, Object?>? _last; // the answer of this run
  bool _refused = false;
  int? _answeredAt;
  bool _read = false;
  bool _stopped = false;
  // waiting for an answer, or to try again
  bool _busy = false;
  int _backoff = 0;
  Timer? _timer;

  bool _isFresh(Object? at) {
    final now = _now();
    return at is int && at <= now && now - at < _fresh.inMilliseconds;
  }

  /// One more that wants to know. It gets the last answer now, if there is one.
  void listen(SettingsListener listener) {
    _listeners.add(listener);
    final last = _last;
    if (last != null) listener.answered(last);
    if (_refused) listener.refused();
  }

  bool get _isWanted => _listeners.any((l) => l.isWanted);

  /// Asks, unless the last answer is still good or a request is already on its way.
  void refresh() {
    if (_stopped || _busy || _isFresh(_answeredAt) || !_isWanted) return;
    _busy = true;
    // after what is running now: `init` comes before the app's first drawing
    _later(0);
  }

  /// Asks nothing more.
  void stop() {
    _stopped = true;
    _timer?.cancel();
  }

  void _later(int seconds) => _timer = Timer(Duration(seconds: seconds), () => unawaited(_ask()));

  Future<void> _ask() async {
    if (!_read) {
      _read = true;
      final saved = await _store.readJson(_file);
      if (saved is Map && saved['key'] == _config.key && saved['host'] == _config.host && _isFresh(saved['at'])) {
        _answeredAt = saved['at'] as int;
        _busy = false;
        return _answer(saved);
      }
    }
    if (_stopped) return;
    if (!_isWanted) {
      _busy = false;
      return;
    }
    final answer = await _request();
    if (_stopped) return;
    if (answer == null || isTemporary(answer.status)) {
      _backoff = min(_longestBackoff, max(1, _backoff * 2));
      return _later(_backoff);
    }
    _busy = false;
    _backoff = 0;
    if (answer.status < 200 || answer.status >= 300) {
      stop();
      _refused = true;
      return _tell((l) => l.refused());
    }
    final body = answer.body;
    final read = body == null ? null : attempt<Object?>(() => jsonDecode(utf8.decode(body)), null);
    // written like Fita's answer, so that both are read the same way
    final parts = <Object?, Object?>{
      if (read is Map)
        for (final name in _parts) name: read[name],
    };
    final now = _answeredAt = _now();
    unawaited(_store.write(_file, jsonEncode({'key': _config.key, 'host': _config.host, 'at': now, ...parts})));
    _answer(parts);
  }

  /// The answer, or `null` when there was none.
  Future<Response?> _request() async {
    try {
      final url = '${_config.host}/v1/app?key=${Uri.encodeQueryComponent(_config.key)}';
      return await _transport.get(url, {'user-agent': _config.headers['user-agent']!}, _maxAnswer).timeout(_wait);
    } catch (_) {
      return null;
    }
  }

  void _answer(Map<Object?, Object?> answer) {
    if (_stopped) return;
    _last = answer;
    _tell((l) => l.answered(answer));
  }

  void _tell(void Function(SettingsListener listener) what) {
    for (final listener in _listeners) {
      _guard.call('app', null, () => what(listener));
    }
  }
}
