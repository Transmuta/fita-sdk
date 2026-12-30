// One visit being recorded, cut into chunks (contract/device_replay.json). It decides once per visit: all of it goes, or
// it waits in memory, the last minute only, for an error, or nothing is kept at all.

import 'dart:collection';
import 'dart:math';

import 'package:fita_sh/bridge.dart';

import 'events.dart';
import 'wanted.dart';

const _chunkMs = 10000;
const _chunkBytes = 128 * 1024;
const _maxFrames = 60;
const _maxNumber = 1999;
const _visitMs = 60 * 60000;
const _perMinute = 28; // Fita takes 30
const _heldMs = 60000;
const _heldBytes = 1024 * 1024;
// a picture this close to a screen that is never recorded may already be of it
const _nearMs = 1000;
const _ragePoints = 30;
const _maxEarly = 20;

enum _Mode { all, onError, none }

class _Chunk {
  _Chunk(this.view, this.path, this.began);

  final List<Event> events = [];
  final int view;
  final String path;
  final int began;
  int ended = 0;
  int bytes = 0;
  int frames = 0;
  bool saysScreen = false;
}

/// One visit being recorded.
class Recorder {
  /// [send] takes a chunk that is ready, and [alarm] calls [tick] in a while.
  Recorder(this._link, {required this.send, required this.alarm, this.ignored = const []});

  final ReplayLink _link;

  /// Takes a chunk that is ready.
  final void Function(Map<String, Object?> chunk) send;

  /// Calls [tick] after so many ms.
  final void Function(int millis) alarm;

  /// The screens that the app never records.
  final List<RegExp> ignored;

  Wanted? _wanted;
  _Mode _mode = _Mode.none;
  String _visitor = '';
  String? _session;
  int _startedAt = 0;
  int _seq = 0;
  int _view = -1;
  String? _path;
  bool _isRecorded = false;
  int _notBefore = 0; // the picture of a screen that is never recorded may still be on its way out
  _Chunk? _open;
  bool _opened = false; // did this view have its first chunk?
  Picture? _picture; // the last one, for a chunk that has to begin with it
  int _width = 0;
  int _height = 0;
  final _held = Queue<_Chunk>();
  final _sent = Queue<int>();
  final List<Event> _early = [];
  final _touches = Queue<({int at, int x, int y})>();

  /// How many chunks wait for an error.
  int get waiting => _held.length;

  /// The visit may be another, or nothing may be recorded anymore ([visitor] is `null`). [draw] is from 0 to 1.
  void visit(String? visitor, String session, int startedAt, Map<Object?, Object?> replay, double draw) {
    if (visitor == null) {
      _forget();
      _session = null;
      return;
    }
    if (session == _session) return; // a change in Fita is for the next visit
    close();
    _forget();
    _visitor = visitor;
    _session = session;
    _startedAt = startedAt;
    _seq = 0;
    _view = -1;
    final wanted = _wanted = Wanted.read(replay);
    if (wanted == null) return;
    final last = _link.saved;
    if (last['session'] == session) {
      _seq = _number(last['seq']);
      _view = _number(last['view']);
      _mode = _Mode.values.asNameMap()[last['mode']] ?? _Mode.none;
    } else {
      _mode = _drawn(wanted, draw);
    }
    _save();
    final path = _path;
    if (path != null) _enter(path);
  }

  static _Mode _drawn(Wanted wanted, double draw) {
    if (draw < wanted.sampleRate) return _Mode.all;
    final again = (draw - wanted.sampleRate) / (1 - wanted.sampleRate);
    return wanted.onError >= 1 || again < wanted.onError ? _Mode.onError : _Mode.none;
  }

  static int _number(Object? value) => value is int ? value : 0;

  void _save() => _link.save({'session': _session, 'seq': _seq, 'view': _view, 'mode': _mode.name});

  // nothing of the visit stays
  void _forget() {
    _mode = _Mode.none;
    _open = null;
    _opened = false;
    _picture = null;
    _held.clear();
    _early.clear();
    _touches.clear();
  }

  /// Whether a picture of the screen is of any use at this time.
  bool isOn(int now) =>
      _mode != _Mode.none &&
      _isRecorded &&
      now >= _notBefore &&
      now - _startedAt < _visitMs &&
      _seq <= _maxNumber &&
      _view <= _maxNumber;

  /// The recording ends here for this visit: it was too much for the device.
  void stop() {
    close();
    _forget();
    if (_session != null) _save();
  }

  /// The screen in front.
  void screen(String next, int now) {
    if (next.isEmpty || next == _path) return;
    final was = _path == null || _isRecorded;
    _path = next;
    final will = _mode != _Mode.none && _isAllowed(next);
    if (was && !will) _trim(now - _nearMs);
    close();
    if (!was && will) _notBefore = now + _nearMs;
    _enter(next);
  }

  void _enter(String next) {
    if (_mode == _Mode.none) return;
    _view++;
    _isRecorded = _isAllowed(next);
    _opened = false;
    _picture = null;
    _early.clear();
    _touches.clear();
  }

  bool _isAllowed(String screen) => _wanted!.has(screen) && !matches(ignored, screen);

  static int _at(Event event) => event['timestamp']! as int;

  // what happened after `from` was already of the next screen
  void _trim(int from) {
    final open = _open;
    if (open == null) return;
    open.events.removeWhere((e) => _at(e) > from);
    // without the page there is nothing to swap the picture of
    if (open.events.isEmpty || (open.events.length < 3 && open.saysScreen)) _open = null;
  }

  /// Whether there is no picture yet of this screen. Then one goes even if it is like the last one.
  bool get isBlank => !_opened;

  /// One more picture, of a screen with this size in points.
  void frame(Picture next, int width, int height, int at) {
    if (!isOn(at)) return;
    final turned = _picture != null && (width != _width || height != _height);
    if (turned) close();
    final first = !_opened;
    _width = width;
    _height = height;
    final chunk = first || turned ? _chunk(at, isNew: true) : _chunk(at);
    if (first || turned) {
      _page(chunk, next, at);
    } else {
      chunk.events.add(frameEvent(at, next));
    }
    if (first) {
      chunk.events.add(screenEvent(at + 2, _path!));
      chunk.saysScreen = true;
      for (final e in _early) {
        chunk.events.add({...e, 'timestamp': max(_at(e), at + 2)});
      }
      _early.clear();
    }
    _opened = true;
    _picture = next;
    chunk.bytes += next.bytes.length;
    chunk.frames++;
    if (chunk.bytes >= _chunkBytes || chunk.frames >= _maxFrames) close();
  }

  void _page(_Chunk chunk, Picture picture, int at) =>
      chunk.events.addAll([sizeEvent(at, _width, _height), snapshotEvent(at + 1, picture)]);

  // What waits for an error may lose its beginning: there, each chunk begins with the page. One that is new is about to
  // get its own.
  _Chunk _chunk(int at, {bool isNew = false}) {
    if (_open case final open? when at - open.began >= _chunkMs) close();
    final now = _open;
    if (now != null) return now;
    final next = _open = _Chunk(_view, _path!, at);
    alarm(_chunkMs);
    final picture = _picture;
    if (!isNew && _mode == _Mode.onError && picture != null) {
      _page(next, picture, at);
      next.bytes = picture.bytes.length;
    }
    return next;
  }

  /// Closes the chunk that is past its time.
  void tick(int now) {
    final open = _open;
    if (open == null) return;
    final left = open.began + _chunkMs - now;
    if (left <= 0) {
      close();
    } else {
      alarm(min(left, _chunkMs));
    }
  }

  /// The finger came down here and up again, in points, on a screen with this size.
  void touch(int x, int y, int width, int height, int at) {
    if (!isOn(at)) return;
    _touches.removeWhere((t) => at - t.at > 1000);
    final near = _touches.where((t) => sqrt(pow(t.x - x, 2) + pow(t.y - y, 2)) <= _ragePoints).length;
    _touches.add((at: at, x: x, y: y));
    _happened(touchEvent(at, x, y, width, height, near + 1), at);
  }

  void _happened(Event event, int at) {
    if (_opened) {
      _chunk(at).events.add(event);
    } else if (_early.length < _maxEarly) {
      _early.add(event);
    }
  }

  /// An error is on its way to Fita: it closes the chunk, and what waited for one goes.
  void error(String message, String where, int at) {
    if (_mode == _Mode.none) return;
    if (isOn(at)) _happened(errorEvent(at, message, where), at);
    close();
    if (_mode != _Mode.onError) return;
    _mode = _Mode.all;
    var last = -1;
    for (final chunk in _held) {
      // the one that said which screen it is may have been let go
      if (chunk.view != last && !chunk.saysScreen) chunk.events.insert(2, screenEvent(chunk.began + 2, chunk.path));
      last = chunk.view;
      _send(chunk);
    }
    _held.clear();
    _save();
  }

  /// What there is goes to the queue.
  void close() {
    final chunk = _open;
    _open = null;
    if (chunk == null || chunk.events.isEmpty) return;
    chunk.ended = _at(chunk.events.last);
    if (_mode == _Mode.all) {
      _send(chunk);
      _save();
      return;
    }
    _held.addLast(chunk);
    var bytes = _held.fold(0, (n, each) => n + each.bytes);
    while (_held.length > 1 && (chunk.ended - _held.first.ended > _heldMs || bytes > _heldBytes)) {
      bytes -= _held.removeFirst().bytes;
    }
  }

  void _send(_Chunk chunk) {
    _sent.removeWhere((at) => chunk.ended - at > 60000);
    if (_seq > _maxNumber || chunk.view > _maxNumber) return;
    if (_sent.length >= _perMinute) {
      // it is lost, maybe with the page of its screen: what comes next begins with a new one
      if (chunk.view == _view) _opened = false;
      return;
    }
    _sent.addLast(chunk.ended);
    send({
      'session_id': _session,
      'visitor_id': _visitor,
      'person_id': _link.personId,
      'env': _link.env,
      'device': 'app',
      'os': _link.os,
      'seq': _seq++,
      'view': chunk.view,
      'started_at': _startedAt,
      'path': chunk.path,
      'events': chunk.events,
    });
  }
}
