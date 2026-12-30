// The device's traces, put together: what happened in the app (the start, the screens and the requests), who decides
// what goes (`traces.dart`) and what Fita says about how much (`settings.dart`). Off in Fita, which is the default, off
// in the code, in `development` or outside a phone, nothing is measured nor sent.

import 'dart:async';

import 'config.dart';
import 'device.dart';
import 'failures.dart';
import 'guard.dart';
import 'lanes.dart';
import 'outbox.dart';
import 'request.dart';
import 'scope.dart';
import 'settings.dart';
import 'traces.dart';
import 'visit.dart';

// Past these, something else was in the way. The native part already holds both.
const _longestCold = Duration(seconds: 60);
const _longestWarm = Duration(seconds: 10);

// the priorities in a full queue: the failed request is the last to go
const _normal = 1;
const _failed = 3;

/// The device's traces.
class Tracing implements SettingsListener {
  /// With the parts of the client. [now] is the time of day, and [clock], one that never goes back.
  Tracing(
    this._config,
    this._device,
    this._guard,
    this._settings,
    this._scope,
    this._visit,
    this._lanes,
    this._outbox, {
    required int Function() now,
    required Duration Function() clock,
  }) : _now = now,
       _clock = clock {
    _tracer = Tracer(isAllowed: () => _visit.consented, send: _send);
    _lanes.onSpansOff = _off;
    _settings.listen(this);
    if (!_config.traces) _off();
  }

  final Config _config;
  final Device _device;
  final Guard _guard;
  final Settings _settings;
  final Scope _scope;
  final Visit _visit;
  final Lanes _lanes;
  final Outbox _outbox;
  final int Function() _now;

  final Duration Function() _clock;

  late final Tracer _tracer;
  bool _stopped = false;

  /// Whether what happens now is worth measuring.
  bool get measures => _tracer.measures;

  /// Listens to the app's starts, which only the native part can measure: when Dart runs, most of it is over, and
  /// nothing here says when and why the process was born.
  Future<void> watchStarts() async {
    while (!_stopped) {
      final start = await _device.nextStart();
      // an app built before the native part measured it: there are no starts
      if (start == null || _stopped) return;
      if (start.took > (start.cold ? _longestCold : _longestWarm)) continue;
      _guard.call('starts', null, () {
        _tracer.add(Span.start(cold: start.cold, startMs: start.at, took: start.took, sessionId: _visit.sessionId));
      });
    }
  }

  /// The app's first frame is on the screen, since [ago]: iOS counts the start up to it, and Android sees it by itself.
  void drawn(Duration? ago) {
    if (!_stopped) _device.drawn(ago);
  }

  /// Asks Fita how much to send, if it is time to.
  void refresh() => _settings.refresh();

  /// The user withdrew consent: what was not sent leaves the device.
  void withdraw() {
    _tracer.drop();
    _lanes.dropSpans();
  }

  /// Nothing more is measured. What waits in the queue stays there.
  void stop() {
    _stopped = true;
    _tracer.stop();
  }

  /// A [screen] had its first drawing, [took] after what brought it.
  void screen(String screen, int startMs, Duration took) =>
      _tracer.add(Span.screen(screen, startMs: startMs, took: took, sessionId: _visit.sessionId));

  /// A request is about to go out. The header goes only when it [isTarget].
  FitaRequest request(String method, Uri url, {required bool isTarget}) {
    final ids = newIds();
    final header = isTarget ? headerOf(ids) : null;
    if (!measures) return FitaRequest(header, null);
    final startMs = _now();
    final from = _clock();
    final screen = _scope.screen;
    return FitaRequest(header, (outcome) {
      final took = _clock() - from;
      _guard.call('request', null, () {
        void add(int status, String? failure) => _tracer.add(
          Span.request(
            method.trim().toUpperCase(),
            url.toString(),
            screen: screen,
            startMs: startMs,
            took: took,
            sessionId: _visit.sessionId,
            status: status,
            failure: failure,
          ),
          ids,
        );
        _tellEnd(outcome, add);
      });
    });
  }

  void _tellEnd(Outcome outcome, void Function(int status, String? failure) add) {
    final (:status, :error, :isCancelled) = outcome;
    if (isCancelled) return add(0, 'abort');
    if (error == null) return add(status, null);
    final answered = statusOf(error);
    if (answered > 0) return add(answered, null);
    final failure = failureOf(error);
    if (failure != lookupFailure) return add(0, failure);
    unawaited(
      _guard.later('request', null, () async {
        final reason = switch (await _device.isOnline()) {
          null => 'network',
          true => 'dns',
          false => 'offline',
        };
        _guard.call('request', null, () => add(0, reason));
      }),
    );
  }

  void _send(SpanIds ids, Span span) {
    _outbox.send(
      _lanes.spans,
      'span',
      {'name': span.name, 'attributes': span.attributes},
      span.isError ? _failed : _normal,
      (clean) => span.toOtlp(clean, ids),
    );
    // an answer past its 5 minutes is asked for again
    refresh();
  }

  @override
  bool get isWanted => !_stopped && _visit.consented;

  @override
  void answered(Map<Object?, Object?> answer) {
    if (_stopped) return;
    final rate = readRate(answer);
    if (rate > 0 && _visit.consented) {
      _lanes.openSpans();
    } else {
      _lanes.dropSpans();
    }
    _tracer.rate = rate;
  }

  @override
  void refused() => _off();

  // the app or the project does not want the device's traces: until the next launch
  void _off() {
    stop();
    _lanes.dropSpans();
  }
}
