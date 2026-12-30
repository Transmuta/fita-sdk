// The user's flags: Fita's last answer (`POST /v1/flags`), in memory and on the device, and the decision right
// away, without the network. Fita is the one that decides, because the public key does not read the rules.
//
// A task fetches when asked to (in `init` and in `identify`), and tries again when there is no network. With Fita
// unreachable, and after `close`, the last answer that arrived applies.

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'analytics.dart';
import 'config.dart';
import 'guard.dart';
import 'person.dart';
import 'scope.dart';
import 'store.dart';
import 'text.dart';
import 'transport.dart';
import 'visit.dart';

const _file = 'flags';
const _savedTtl = Duration(hours: 24);
const _exposureTtl = Duration(hours: 24);
const _maxExposures = 10000;
const _maxBody = 1024 * 1024;

// the cap on the wait between fetches without the network, in seconds
const _maxWait = 60.0;

// what Fita answered for a flag; the value is empty for one that only has a variant
typedef _Answer = ({String variant, String value});

/// The user's flags.
class Flags {
  /// With no answer at all until [load], with the client's clock.
  Flags(this._config, this._transport, this._guard, this._store, this._visit, this._scope, this._analytics, this._now);

  final Config _config;
  final Transport _transport;
  final Guard _guard;
  final Store _store;
  final Visit _visit;
  final Scope _scope;
  final Analytics _analytics;
  final int Function() _now;

  Map<String, _Answer> _answers = const {};
  bool _loaded = false; // there is an answer for the current user
  int _wanted = 0; // how many fetches have been asked for
  int _done = 0; // up to which of them is settled
  bool _closed = false;
  Completer<void> _wake = Completer<void>();
  final List<Completer<bool>> _waiters = [];
  // when each user last saw each variant of each flag
  final Map<String, int> _exposed = {};

  // ----- the decision -----

  /// On/off, or [fallback] without an answer.
  bool isOn(String name, bool fallback) {
    final answer = _decide(name);
    return answer == null ? fallback : answer.variant == 'on';
  }

  /// The configuration flag's value or, for the others, the variant; [fallback] without an answer.
  String variant(String name, String fallback) {
    final answer = _decide(name);
    if (answer == null) return fallback;
    return answer.value.isEmpty ? answer.variant : answer.value;
  }

  _Answer? _decide(String name) {
    final answer = _answers[name];
    // after close, only the answer: nothing goes out, not even to the native part
    if (answer == null || _closed) return answer;
    _scope.see(name, answer.variant);
    if (_visit.consented && _firstToday(name, answer.variant)) _analytics.exposure(name, answer.variant);
    return answer;
  }

  // one whose variant changed counts in the new one too
  bool _firstToday(String name, String variant) {
    final key = '$name\u0000$_personId\u0000$variant';
    final now = _now();
    final last = _exposed[key];
    if (last != null && now - last <= _exposureTtl.inMilliseconds && now >= last) return false;
    if (_exposed.length > _maxExposures) _exposed.clear();
    _exposed[key] = now;
    return true;
  }

  // ----- the wait -----

  /// Waits for the current user's answer for up to [timeout]. `true` if it arrived.
  Future<bool> ready(Duration timeout) async {
    if (_loaded) return true;
    if (_closed) return false;
    final waiter = Completer<bool>();
    _waiters.add(waiter);
    return waiter.future.timeout(
      timeout,
      onTimeout: () {
        _waiters.remove(waiter);
        return _loaded;
      },
    );
  }

  void _answerWaiters(bool arrived) {
    for (final waiter in _waiters) {
      waiter.complete(arrived);
    }
    _waiters.clear();
  }

  void _take(Map<String, _Answer> answers) {
    _answers = answers;
    _loaded = true;
    _answerWaiters(true);
  }

  // ----- whose they are -----

  String get _personId => _scope.person?.id ?? _visit.visitorId;

  String get _key => '${_config.env}:$_personId';

  /// Starts fetching.
  void start() => unawaited(_run());

  /// Asks Fita for the flags and, until they arrive, takes the ones saved for the current user (up to 24 h).
  /// [changed]: what decides them changed, and the answer in memory does not count for [ready]. [saved]: the ones on
  /// the device apply; not when only what is known of the same user changed, for they were decided without it.
  Future<void> load({bool changed = false, bool saved = true}) async {
    final key = _key;
    _wanted++;
    if (changed) _loaded = false;
    _wakeUp();
    if (!saved || !_visit.consented) return;
    final kept = await _store.readJson(_file);
    // Fita's may have arrived in the middle of the read, or the user may have changed again
    if (kept is! Map || kept['key'] != key || key != _key || _loaded) return;
    final at = kept['at'];
    final now = _now();
    if (at is int && now - at < _savedTtl.inMilliseconds && now >= at) _take(_read(kept['flags']));
  }

  Future<void> _save(String key, Map<String, _Answer> answers) => _store.write(
    _file,
    jsonEncode({
      'key': key,
      'at': _now(),
      'flags': {
        for (final MapEntry(key: name, value: answer) in answers.entries)
          name: {'variant': answer.variant, 'value': answer.value},
      },
    }),
  );

  /// Deletes the saved ones from the device. The ones in memory still apply.
  Future<void> forget() => _store.delete(_file);

  // the `flags` of the answer, or of what was saved; whatever does not have the expected shape is left out
  static Map<String, _Answer> _read(Object? raw) => {
    if (raw is Map)
      for (final MapEntry(key: name, value: answer) in raw.entries)
        if (name is String && answer is Map)
          if (answer['variant'] case final String variant)
            name: (
              variant: variant,
              value: switch (answer['value']) {
                final String value => value,
                _ => '',
              },
            ),
  };

  // ----- the fetch -----

  void _wakeUp() {
    if (!_wake.isCompleted) _wake.complete();
  }

  // until someone asks for another fetch, or for up to `seconds`
  Future<void> _sleep([double? seconds]) {
    _wake = Completer<void>();
    if (seconds == null) return _wake.future;
    return _wake.future.timeout(Duration(milliseconds: (seconds * 1000).round()), onTimeout: () {});
  }

  Future<void> _run() async {
    var backoff = 0.0;
    while (!_closed) {
      if (_wanted == _done) {
        await _sleep();
        continue;
      }
      if (backoff > 0) {
        await _sleep(backoff);
        if (_closed) return;
      }
      final asked = _wanted;
      if (await _fetch(asked)) {
        if (asked == _wanted) _done = asked;
        backoff = 0;
      } else {
        backoff = min(_maxWait, backoff > 0 ? backoff * 2 : 1.0);
      }
    }
  }

  // one fetch; `true` if repeating is no use: the answer arrived, or Fita rejected it
  Future<bool> _fetch(int asked) async {
    final key = _key;
    try {
      final r = await _transport.call('${_config.host}/v1/flags', _config.headers, encodeJson(_question()), _maxBody);
      if (r.status < 200 || r.status >= 300) return _refused(r.status);
      final body = r.body;
      final parsed = body == null ? null : jsonDecode(utf8.decode(body, allowMalformed: true));
      if (parsed is! Map) return false;
      // the user changed in the middle: the new fetch applies
      if (asked != _wanted || key != _key || _closed) return true;
      final answers = _read(parsed['flags']);
      _take(answers);
      if (_visit.consented) await _save(key, answers);
      return true;
    } catch (_) {
      // no network, or an answer that cannot be read
      return false;
    }
  }

  Map<String, Object?> _question() => {'env': _config.env, 'context': contextOf(_personId, _scope.person, 'app')};

  // warns, if there is something to warn about; `true` if it is final, and `false` if the next one may work
  bool _refused(int status) {
    if (status == 401 || status == 403) {
      _guard.warn('flags', 'the flags were rejected ($status): check the public key and the plan.');
      return true;
    }
    if (status >= 300 && status < 400) {
      _guard.warn(
        'flags',
        'the address answered with a redirect ($status), which the SDK does not follow; check the host',
      );
      return true;
    }
    return status >= 400 && status < 500 && status != 408 && status != 429;
  }

  /// Nobody fetches anymore, and whoever was waiting stops waiting. The last answer still applies.
  void close() {
    _closed = true;
    _wakeUp();
    _answerWaiters(false);
  }
}
