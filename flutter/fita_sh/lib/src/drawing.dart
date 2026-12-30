// How long a screen took to appear: from the navigation (the tap, before Flutter builds anything) to the end of the
// first frame with the screen in it, on the screen. Flutter itself says when that frame was over (`FrameTiming`), up to
// a second later in release.
//
// A screen with no known beginning is not measured: the first one, which belongs to the app's start; one that a build
// brought without a navigation of the `Router` before it (`router_watch.dart`); one the user is dragging back, which was
// already there; and the one the app names by hand (`Fita.screen`).

import 'dart:async';
import 'dart:ui';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'client.dart';
import 'router_watch.dart';
import 'safe.dart';

/// Past this, something else was in the way.
const _longest = Duration(seconds: 10);

/// What is being measured.
class _Wait {
  _Wait(this.route, this.from, this.other);

  final Route<dynamic> route;
  final Moment from;

  /// The one that came before in the same build, in another `Navigator`: a shell can build ahead a tab nobody sees yet.
  final _Wait? other;

  /// The end of its frame's build.
  Duration built = Duration.zero;
}

enum _Seen { drawn, hidden, absent }

/// Measures the screens of the `Navigator`.
class Drawing {
  /// For the screens of [_client].
  Drawing(this._client);

  final Client _client;
  late final _router = RouterWatch(() => _client.measures ? _now() : null);

  Moment _now() => (at: _client.now, clock: _client.clock);

  /// The number of the frame being drawn, which the tests give: theirs have none.
  @visibleForTesting
  static int Function() frameNumber = _engineFrame;

  static int _engineFrame() => PlatformDispatcher.instance.frameData.frameNumber;

  /// The screen that no frame has yet.
  _Wait? _waiting;

  /// The ones whose frame has not been reported yet, by its number.
  final _built = <int, _Wait>{};
  bool _listening = false;

  /// The navigation brought [route] just now. [isFirst] is the first page of a `Navigator`, which comes with it.
  void brought(Route<dynamic> route, {bool isFirst = false}) {
    if (!_client.measures) return cancel();
    final binding = WidgetsBinding.instance;
    _router.find(route.navigator?.context);
    if (!binding.firstFrameRasterized) return cancel();
    final Moment from;
    if (binding.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      final beginning = _router.beginning;
      if (beginning == null) return isFirst ? null : cancel();
      from = beginning;
    } else {
      if (isFirst) return;
      _router.forget();
      from = _now();
    }
    // two in a row, before anything is drawn, are one wait
    final before = _waiting;
    final mine = _Wait(route, before?.from ?? from, isFirst ? before : null);
    _waiting = mine;
    if (!_listening) {
      _listening = true;
      binding.addTimingsCallback(_onTimings);
    }
    _watch(mine);
  }

  /// A page without a name came: there is nothing to call what was waiting. One inside it may still have a name.
  void unnamed() {
    _waiting = null;
    _rest();
  }

  /// The app left the screen: what no frame had yet has no end.
  void cancel() {
    _router.rest();
    unnamed();
  }

  /// Nothing more is measured.
  void close() {
    _built.clear();
    cancel();
    _router.detach();
  }

  void _watch(_Wait mine, {bool isAgain = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // another screen took its place before it was drawn
      if (_waiting != mine) return;
      var it = mine;
      var seen = _seen(it.route);
      for (var other = it.other; seen == _Seen.absent && other != null; other = it.other) {
        it = other;
        seen = _seen(it.route);
      }
      // Flutter keeps a new page out of sight for one frame, to measure it for a `Hero`; more than one is something else
      if (seen == _Seen.hidden && !isAgain) return _watch(mine, isAgain: true);
      _waiting = null;
      final frame = frameNumber();
      if (seen != _Seen.drawn || frame < 0) return _rest();
      _built[frame] = it;
      // after what else the app left for the end of this frame, which is when the build is over
      scheduleMicrotask(() => it.built = _client.clock);
    });
  }

  // how the frame that has just been built has the page, on its own or inside another one
  static _Seen _seen(Route<dynamic> route) {
    final context = route is ModalRoute ? route.subtreeContext : null;
    // the tab of a shell that is built ahead of time is not on the screen
    if (context == null || !TickerMode.getValuesNotifier(context).value.enabled) return _Seen.absent;
    var seen = _Seen.drawn;
    context.visitAncestorElements((element) {
      final widget = element.widget;
      if (widget is Offstage && widget.offstage) seen = _Seen.hidden;
      return seen == _Seen.drawn;
    });
    return seen;
  }

  void _onTimings(List<FrameTiming> timings) => attempt(() {
    for (final timing in timings) {
      final frame = timing.frameNumber;
      final done = _built.remove(frame);
      // a frame that was never put on the screen is not reported
      _built.removeWhere((number, _) => number < frame);
      if (done == null) continue;
      // only what is between two times of the same clock: Flutter's is not the one of `Stopwatch`
      final raster =
          timing.timestampInMicroseconds(FramePhase.rasterFinish) -
          timing.timestampInMicroseconds(FramePhase.buildFinish);
      final took = done.built - done.from.clock + Duration(microseconds: raster);
      final name = done.route.settings.name ?? '';
      if (took <= _longest) _client.screenDrawn(name, done.from.at, took);
    }
    _rest();
  }, null);

  /// Flutter only has to report the frames while there is one to wait for.
  void _rest() {
    if (!_listening || _waiting != null || _built.isNotEmpty) return;
    _listening = false;
    WidgetsBinding.instance.removeTimingsCallback(_onTimings);
  }
}
