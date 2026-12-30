// The device (the Analytics visitor) and the current visit, and the consent, which decides whether both are saved.
// Without it, the ids exist only in memory, and no event goes out.

import 'dart:convert';

import 'ids.dart';
import 'store.dart';

const _visitorFile = 'visitor';
const _sessionFile = 'session';

// after this long in the background, coming back is another visit
const _idle = Duration(minutes: 30);

final _idShape = RegExp(r'^[a-z0-9]{8,64}$');

/// The visitor, the visit and the consent.
class Visit {
  /// A new visit, only in memory until [load].
  Visit(this._store, this._now, {required this.consented}) : _started = _now(), _lastSeen = _now();

  final Store _store;
  final int Function() _now;
  String _visitorId = randomId();
  String _sessionId = randomId();
  int _started;
  int _lastSeen;

  /// Whether the user let Analytics go out.
  bool consented;

  /// The device's id.
  String get visitorId => _visitorId;

  /// The visit's id.
  String get sessionId => _sessionId;

  /// When the visit started, in ms since 1970.
  int get started => _started;

  /// Reads from the device the ids from last time, or writes the current ones. Consent can be withdrawn in the middle
  /// of the read, and then nothing is written.
  Future<void> load() async {
    if (!consented) return;
    final now = _now();
    final saved = (await _store.read(_visitorFile))?.trim();
    if (!consented) return;
    if (saved != null && _idShape.hasMatch(saved)) {
      _visitorId = saved;
    } else {
      await _store.write(_visitorFile, _visitorId);
    }
    final last = await _store.readJson(_sessionFile);
    if (last is Map) _continue(last, now);
    _lastSeen = now;
    await save();
  }

  // the app closed and opened again soon: it is the same visit
  void _continue(Map<Object?, Object?> last, int now) {
    final id = last['id'];
    final seen = last['last'];
    final started = last['started'];
    if (id is! String || !_idShape.hasMatch(id) || seen is! int || _isIdle(seen, now)) return;
    _sessionId = id;
    _started = started is int ? started : now;
  }

  // a clock that went backwards also ends the visit
  static bool _isIdle(int seen, int now) => now - seen > _idle.inMilliseconds || now < seen;

  /// The app did something now.
  void touch() => _lastSeen = _now();

  /// The app came back to the foreground. `true` if another visit starts.
  bool resume() {
    final now = _now();
    final another = _isIdle(_lastSeen, now);
    if (another) {
      _sessionId = randomId();
      _started = now;
    }
    _lastSeen = now;
    return another;
  }

  /// Saves the visit, with the last time the app did something.
  Future<void> save() async {
    if (!consented) return;
    await _store.write(_sessionFile, jsonEncode({'id': _sessionId, 'started': _started, 'last': _lastSeen}));
  }

  /// The user withdrew consent: the ids leave the device.
  Future<void> withdraw() async {
    consented = false;
    await Future.wait([_store.delete(_visitorFile), _store.delete(_sessionFile)]);
  }
}
