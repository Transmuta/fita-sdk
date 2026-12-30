// How often to take a picture: one per second, and fewer when that weighs on the device. What it costs is measured here,
// on this device and with this app's screens; past a limit, the recording stops by itself.
//
// On iOS it is a budget (Budget), and everything the recording does counts. On Android, only what makes a picture does:
// the reading and the drawing.

import 'dart:math';

const _usual = 1000;
const _slowest = 6000;
const _calm = 3000;
// of the thread that draws the app, 4 ms in each second; of the other one, 17 ms (storing, packing and sending come on top)
const _mainShare = 250;
const _workShare = 60;
const _mainLimit = 25.0;
const _workLimit = 200.0;
// the first ones, with the code still cold, say little
const _enough = 5;

/// How often to take a picture.
class Pace {
  double _main = 0;
  double _work = 0;
  final List<double> _lately = []; // of the thread that draws the app, the last ones
  int _pictures = 0;
  int _over = 0; // in a row
  bool _isCalm = false;

  /// Whether the device is hot: no picture meanwhile.
  bool isPaused = false;

  /// What one picture took, in ms, of the thread that draws the app and of the other.
  void took(double onMain, double onWork) {
    if (_pictures++ == 0) return; // the first one also pays for loading the code
    final part = _pictures < _enough ? 1.0 / (_pictures - 1) : 0.2;
    // the thread may have waited for something else: however long, one alone does not take the mean past the limit
    _main += (min(onMain, _mainLimit * 2) - _main) * part;
    _work += (min(onWork, _workLimit * 2) - _work) * part;
    _remember(onMain);
    _over = _main > _mainLimit || _work > _workLimit ? _over + 1 : 0;
  }

  void _remember(double onMain) {
    _lately.add(onMain);
    if (_lately.length > _enough) _lately.removeAt(0);
  }

  /// What was done besides: [onMain], on the thread that draws the app, and [other], anywhere else.
  void spent({double onMain = 0, double other = 0}) {}

  /// How long until what was spent is paid.
  Duration get owed => Duration.zero;

  /// Whether the battery saver is on, or the device warm ([isCalm]), or hot ([isHot]).
  void device({required bool isCalm, required bool isHot}) {
    _isCalm = isCalm;
    isPaused = isHot;
  }

  /// The time between two pictures.
  Duration get interval {
    final wait = max(_main * _mainShare, _work * _workShare);
    return Duration(milliseconds: min(_slowest, max(_isCalm ? _calm : _usual, wait.toInt())));
  }

  /// Whether it is too much for this device, even at the slowest. One hiccup is not: it takes several in a row.
  bool get isOver => _over >= _enough;

  /// Whether one more look at the tree, for a touch, is still cheap. By the middle one of the last pictures: a hiccup does
  /// not lose the touches after it. Fewer than three have no middle one: with the code still cold, it would be the first
  /// screen that loses its touches.
  bool get isLight {
    final lately = [..._lately]..sort();
    return lately.length < 3 || lately[lately.length ~/ 2] * _mainShare <= _usual * 2;
  }
}

// of one core, 40 ms in each second; of the thread that draws the app, 4 ms of them
const _wholeShare = 25;

// What is still to be paid, in ms, and since when.
class _Debt {
  _Debt(this.share, this._at);

  final int share;
  double _left = 0;
  double _at;

  // paid with time: a ms of work for each `share` of them
  void pay(double now) {
    _left = max(0, _left - max(0, now - _at) / share);
    _at = now;
  }

  // the thread may have waited for something else: one hiccup is not a minute without pictures
  void add(double ms, double now) {
    pay(now);
    _left = min(_left + ms, 2 * _slowest / share);
  }

  double wait(double now) {
    pay(now);
    return _left * share;
  }
}

/// A pace in which everything counts, whatever thread it is on and also when no picture came of it: the next one waits
/// until what was spent is paid.
class Budget extends Pace {
  /// With a clock in ms that never goes back.
  Budget(this._now);

  final double Function() _now;
  late final _Debt _whole = _Debt(_wholeShare, _now());
  late final _Debt _ofMain = _Debt(_mainShare, _now());
  double _besides = 0; // since the last picture

  @override
  void took(double onMain, double onWork) {
    spent(onMain: onMain, other: onWork);
    final all = _besides;
    _besides = 0;
    if (_pictures++ == 0) return;
    final part = _pictures < _enough ? 1.0 / (_pictures - 1) : 0.2;
    const limit = _slowest / _wholeShare, mainLimit = _slowest / _mainShare;
    // however long, one alone does not take the mean past the limit
    _main += (min(onMain, mainLimit * 2) - _main) * part;
    _work += (min(all, limit * 2) - _work) * part;
    _remember(onMain);
    _over = _main > mainLimit || _work > limit ? _over + 1 : 0;
  }

  @override
  void spent({double onMain = 0, double other = 0}) {
    final now = _now();
    _whole.add(onMain + other, now);
    _ofMain.add(onMain, now);
    _besides += onMain + other;
  }

  @override
  Duration get interval => Duration(milliseconds: _isCalm ? _calm : _usual);

  @override
  Duration get owed {
    final now = _now();
    return Duration(milliseconds: min(_slowest, max(_whole.wait(now), _ofMain.wait(now)).ceil()));
  }
}
