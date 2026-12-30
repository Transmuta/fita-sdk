// The recording while the app is open: what the SDK says goes to the Recorder, what the Recorder closes goes to the
// SDK's queue, and the Camera looks only when there is something to record.

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:fita_sh/bridge.dart';
import 'package:flutter/foundation.dart';

import 'camera.dart';
import 'events.dart';
import 'pace.dart';
import 'recorder.dart';
import 'screen_device.dart';
import 'wanted.dart';

// What it takes to keep a chunk on the device, to read it again and to send it, in ms. Most of it is on threads of Dart's
// own (the files, the TLS), which it cannot measure: it is a guess, meant to be too much.
const _sending = 10.0;

/// The recording while the app is open.
class Session implements ReplayListener {
  /// With what the platform does.
  Session(this._device);

  final ScreenDevice _device;
  late final ReplayLink _link;
  late final Recorder _recorder;
  late final Camera _camera;
  bool _isOn = false;
  // the chunks leave in order, one at a time; the ones of a visit without consent anymore do not
  Future<void> _packing = Future.value();
  int _round = 0;
  Timer? _alarm;

  /// Turns it on, with the screens that the app never records.
  void start(ReplayLink link, List<String> ignored) {
    _link = link;
    _recorder = Recorder(link, send: _send, alarm: _in, ignored: patternsOf(ignored));
    _camera = Camera(
      _recorder,
      _device,
      () => link.now,
      pace: _paceOf(defaultTargetPlatform),
      whenTooMuch: () {
        _recorder.stop();
        link.warn('weight', 'the session recording weighed too much on this device, and stopped for this visit.');
      },
    )..start();
    _isOn = true;
  }

  static Pace _paceOf(TargetPlatform platform) {
    if (platform != TargetPlatform.iOS) return Pace();
    final clock = Stopwatch()..start();
    return Budget(() => clock.elapsedMicroseconds / 1000);
  }

  void _in(int millis) {
    _alarm?.cancel();
    _alarm = Timer(Duration(milliseconds: millis), () => _recorder.tick(_link.now));
  }

  void _send(Map<String, Object?> chunk) {
    final round = _round;
    _packing = _packing.then((_) async {
      if (round != _round) return;
      try {
        final watch = Stopwatch()..start();
        final body = await pack(chunk);
        // also what the isolate took to begin
        _camera.pace.spent(other: watch.elapsedMicroseconds / 1000);
stdout.writeln('FITA_PACE packing now=${_link.now} other=${watch.elapsedMicroseconds / 1000}');
        if (round != _round) return;
        _link.send(body);
        _camera.pace.spent(other: _sending);
      } catch (_) {
        // no memory for it, maybe: this one is lost
      }
    });
  }

  @override
  void visit(String? visitorId, String sessionId, int startedAt, Map<Object?, Object?> wanted) {
    if (!_isOn) return;
    if (visitorId == null) _round++; // nothing stays, not even what is on its way to the queue
    _camera.turn(); // a picture on its way is of the visit that ends
    _recorder.visit(visitorId, sessionId, startedAt, wanted, Random().nextDouble());
    _camera.isAway = false;
  }

  @override
  void screen(String path) {
    if (!_isOn) return;
    _camera.turn(); // a picture on its way is of the screen that goes
    _recorder.screen(path, _link.now);
  }

  @override
  void error(String message, String where) {
    if (_isOn) _recorder.error(message, where, _link.now);
  }

  @override
  Future<void> background() {
    if (!_isOn) return _packing;
    _camera.isAway = true;
    _recorder.close();
    return _packing;
  }

  @override
  Future<void> closed() {
    if (!_isOn) return _packing;
    _isOn = false;
    _camera.close();
    _alarm?.cancel();
    _recorder.close();
    return _packing;
  }

  @override
  Future<bool> isOnWifi() => _device.isOnWifi();
}
