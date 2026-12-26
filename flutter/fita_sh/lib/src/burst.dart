// The burst cap on logs (`contract/burst.json`): a loop that logs without stopping spends the plan's GB, and the
// user's data, before anyone sees it. Logs at warn and above count apart: a flood of info cannot bury them.

/// The message of the SDK's own log that says what was dropped.
String burstMessage(int count) => 'fita: $count logs dropped by the burst cap';

/// The two windows of a client.
class Burst {
  /// At most [max] logs in each [periodMs]; 0 turns the cap off.
  Burst(int max, int periodMs) : _low = _Window(max, periodMs), _high = _Window(max, periodMs);

  final _Window _low;
  final _Window _high;

  /// Whether the log written at [now] goes out, and how many the window before it dropped, to be said first. [high]:
  /// a log at warn or above.
  ({bool keep, int dropped}) admit(int now, {required bool high}) => (high ? _high : _low).admit(now);

  /// How many were dropped and not said yet. The window goes on, counting drops from zero.
  int drain() => _low.drain() + _high.drain();
}

class _Window {
  _Window(this._max, this._periodMs);

  final int _max;
  final int _periodMs;
  int? _start;
  int _count = 0;
  int _dropped = 0;

  ({bool keep, int dropped}) admit(int now) {
    if (_max <= 0) return (keep: true, dropped: 0);
    var said = 0;
    final start = _start;
    // the device's clock may have gone back, and the window would never end
    if (start == null || now >= start + _periodMs || now < start) {
      said = drain();
      _start = now;
      _count = 0;
    }
    final keep = _count < _max;
    keep ? _count++ : _dropped++;
    return (keep: keep, dropped: said);
  }

  int drain() {
    final n = _dropped;
    _dropped = 0;
    return n;
  }
}
