// Time that only goes by when the test says so, for what waits (the retries, the 5 minutes of an answer). What
// `package:fake_async` does, in the little these tests need: the package has no dependency besides Flutter.

import 'dart:async';
import 'dart:collection';

/// The time of a test, inside [run].
class FakeTime {
  final _microtasks = Queue<void Function()>();
  final _timers = <_FakeTimer>[];

  /// How much has gone by.
  Duration elapsed = Duration.zero;

  /// Runs [body] with the timers and the microtasks in this time.
  static void run(void Function(FakeTime time) body) {
    final time = FakeTime();
    runZoned(
      () => body(time),
      zoneSpecification: ZoneSpecification(
        scheduleMicrotask: (_, _, zone, task) => time._microtasks.add(() => zone.run(task)),
        createTimer: (_, _, zone, after, run) => time._add(after, () => zone.run(run)),
      ),
    );
  }

  Timer _add(Duration after, void Function() run) {
    final timer = _FakeTimer(this, elapsed + (after.isNegative ? Duration.zero : after), run);
    _timers.add(timer);
    return timer;
  }

  /// Runs what was waiting for the current code to end.
  void flushMicrotasks() {
    while (_microtasks.isNotEmpty) {
      _microtasks.removeFirst()();
    }
  }

  /// Lets [duration] go by, with the timers in it, in order.
  void elapse(Duration duration) {
    final end = elapsed + duration;
    flushMicrotasks();
    while (true) {
      _FakeTimer? next;
      for (final timer in _timers) {
        if (timer.at <= end && (next == null || timer.at < next.at)) next = timer;
      }
      if (next == null) break;
      _timers.remove(next);
      if (next.at > elapsed) elapsed = next.at;
      next.run();
      flushMicrotasks();
    }
    elapsed = end;
  }
}

class _FakeTimer implements Timer {
  _FakeTimer(this._time, this.at, this.run);

  final FakeTime _time;
  final Duration at;
  final void Function() run;

  @override
  void cancel() => _time._timers.remove(this);

  @override
  bool get isActive => _time._timers.contains(this);

  @override
  int get tick => isActive ? 0 : 1;
}
