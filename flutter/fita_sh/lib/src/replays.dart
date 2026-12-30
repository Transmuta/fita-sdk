// The core's side of the session recording: which visit it is, what Fita wants of it, and the queue of what is ready to
// go. Whoever takes the pictures is the `fita_sh_replay` package, through `FitaBridge.onReplay`; without it, nothing here
// does anything.

import 'dart:async';
import 'dart:convert';

import 'addresses.dart';
import 'config.dart';
import 'guard.dart';
import 'lanes.dart';
import 'safe.dart';
import 'scope.dart';
import 'settings.dart';
import 'store.dart';
import 'text.dart';
import 'visit.dart';

// where the numbers of the visit's chunks are kept, for the app that closes and opens in the same visit
const _file = 'recording';
const _maxMessage = 500;
const _maxWhere = 300;

/// Whoever takes the pictures of the session recording.
abstract interface class ReplayListener {
  /// The visit, and what Fita wants of it (`replay` in `GET /v1/app`). A `null` [visitorId]: nothing may be recorded,
  /// not even in memory, and what there is must go.
  void visit(String? visitorId, String sessionId, int startedAt, Map<Object?, Object?> wanted);

  /// The screen in front, with its name as it goes to Fita; empty before the first one.
  void screen(String path);

  /// An error that is on its way to Fita.
  void error(String message, String where);

  /// The app left the front: when this ends, all is in the queue.
  Future<void> background();

  /// The SDK is turning off: when this ends, all is in the queue.
  Future<void> closed();

  /// Whether the device is on Wi-Fi (or on a cable). When it can't be told, it is not.
  Future<bool> isOnWifi();
}

/// What the recording asks of the SDK.
abstract interface class ReplayLink {
  /// A chunk, already in the format it is sent in: JSON, in gzip.
  void send(List<int> chunk);

  /// The user, or an empty text.
  String get personId;

  /// The environment.
  String get env;

  /// The system, as in `os_names` of `contract/device_replay.json`.
  String get os;

  /// The time of day of the SDK, in ms since 1970.
  int get now;

  /// What [save] kept, also in another launch.
  Map<Object?, Object?> get saved;

  /// Keeps [state] on the device, for as long as there is consent.
  void save(Map<String, Object?> state);

  /// A warning on the console, at most one per minute for each [topic].
  void warn(String topic, String message);
}

/// The recording, for the client.
class Replays implements SettingsListener, ReplayLink {
  /// With the parts of the client.
  Replays(this._config, this._guard, this._store, this._lanes, this._scope, this._visit, this._settings, this._now) {
    _lanes.onReplaysOff = refused;
  }

  final Config _config;
  final Guard _guard;
  final Store _store;
  final Lanes _lanes;
  final Scope _scope;
  final Visit _visit;
  final Settings _settings;
  final int Function() _now;

  ReplayListener? _listener;
  Map<Object?, Object?>? _wanted; // null: Fita did not answer yet
  Map<Object?, Object?> _saved = const {};
  bool _ready = false;
  bool _over = false;

  /// Someone will take the pictures. `null`: nobody would send them.
  ReplayLink? listen(ReplayListener listener) {
    if (_config.dryRun) {
      _guard.warn('replay:development', 'in development nothing is sent, and so nothing is recorded.');
      return null;
    }
    if (_listener != null || _over) return null;
    _listener = listener;
    _lanes.isOnWifi = listener.isOnWifi;
    unawaited(_load());
    return this;
  }

  // the listener asks for the visit's numbers when it is told of the visit: they are read before
  Future<void> _load() async {
    final file = await _store.readJson(_file);
    if (file is Map) _saved = file;
    _ready = true;
    screen();
    _settings.listen(this);
    _settings.refresh();
  }

  /// The visit, the consent or what Fita wants may have changed.
  void changed() {
    if (!_ready) return;
    final wanted = _wanted;
    final isKnown = wanted != null && _visit.consented && !_over;
    _tell(
      (l) => l.visit(isKnown ? _visit.visitorId : null, _visit.sessionId, _visit.started, isKnown ? wanted : const {}),
    );
  }

  /// The screen in front, with its name as it goes to Fita.
  void screen() => _tell((l) => l.screen(screenTemplate(_scope.screen)));

  /// The app left the front.
  Future<void> background() => _wait((l) => l.background());

  /// The [event] of an error that is on its way to Fita, already without what never leaves the app.
  void failed(Map<String, Object?> event) {
    if (event case {'exception': {'values': [..., final Map<Object?, Object?> error]}}) {
      final type = _text(error['type']);
      final value = _text(error['value']);
      _tell((l) => l.error(cut(value.isEmpty ? type : '$type: $value', _maxMessage), cut(_place(error), _maxWhere)));
    }
  }

  static String _text(Object? value) => value is String ? value : '';

  // cart.dart:42, of the app's own frame closest to the error
  static String _place(Map<Object?, Object?> error) {
    final stack = error['stacktrace'];
    final frames = stack is Map ? stack['frames'] : null;
    if (frames is! List) return '';
    for (final frame in frames.reversed) {
      if (frame is! Map || frame['in_app'] != true) continue;
      final line = frame['lineno'];
      final file = _text(frame['filename']);
      return file.isEmpty || line == null ? file : '$file:$line';
    }
    return '';
  }

  /// The user withdrew consent: nothing stays, on the device or in memory.
  void withdraw() {
    changed();
    _forget();
  }

  void _forget() {
    _saved = const {};
    unawaited(_store.delete(_file));
    _lanes.dropReplays();
  }

  /// The user gave consent again.
  void consented() {
    final wanted = _wanted;
    if (wanted != null) answered({'replay': wanted});
  }

  void _tell(void Function(ReplayListener listener) what) {
    final listener = _listener;
    if (listener == null) return;
    try {
      what(listener);
    } catch (e) {
      _failed(e);
    }
  }

  Future<void> _wait(Future<void> Function(ReplayListener listener) what) async {
    final listener = _listener;
    if (listener == null) return;
    try {
      await what(listener);
    } catch (e) {
      _failed(e);
    }
  }

  void _failed(Object e) => _guard.warn('replay', 'the session recording failed, the app carries on: ${typeName(e)}');

  /// The SDK is turning off. What was recorded is in the queue when this ends.
  Future<void> close() async {
    await _wait((l) => l.closed()); // it still sends what it has
    _listener = null;
    _over = true;
  }

  // ----- what Fita says -----

  @override
  bool get isWanted => _listener != null && !_over && _visit.consented;

  @override
  void answered(Map<Object?, Object?> answer) {
    final replay = answer['replay'];
    final wanted = _wanted = replay is Map ? replay : const {};
    if (wanted['enabled'] == true) {
      _lanes.openReplays(wifiOnly: wanted['wifi_only'] == true);
    } else {
      _lanes.dropReplays();
    }
    changed();
  }

  /// Fita does not take it: nothing else is recorded in this run, and what was waiting is deleted.
  @override
  void refused() {
    _over = true;
    changed();
    _forget();
  }

  // ----- what the recording asks -----

  @override
  void send(List<int> chunk) {
    if (_over || !_visit.consented) return;
    _lanes.sendReplay(chunk);
    // an answer past its 5 minutes is asked for again
    _settings.refresh();
  }

  @override
  String get personId => _scope.person?.id ?? '';

  @override
  String get env => _config.env;

  @override
  String get os => _config.device.os ?? 'Android';

  @override
  int get now => _now();

  @override
  Map<Object?, Object?> get saved => _saved;

  @override
  void save(Map<String, Object?> state) {
    if (!_visit.consented || _over) return;
    _saved = state;
    unawaited(_store.write(_file, jsonEncode(state)));
  }

  @override
  void warn(String topic, String message) => _guard.warn('replay:$topic', message);
}
