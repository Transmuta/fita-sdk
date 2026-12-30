// When a picture is taken and how. Only the reading of the tree is on the thread that draws the app, right after a frame
// is handed over, when nothing waits for it. The drawing of the blocks and the file of the picture are on a thread of the native side,
// and the JSON and the gzip of a chunk, on an isolate of their own (README.md, "What it costs").

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';

import 'averages.dart';
import 'cpu.dart';
import 'fingers.dart';
import 'pace.dart';
import 'palette.dart';
import 'reader.dart';
import 'recorder.dart';
import 'scene.dart';
import 'screen_device.dart';

// image_rules in contract/device_replay.json
const _width = 480;
const _maxSide = 2400;
const _maxPixels = 2600000;

// after something changes, for what comes with it to change too
const _settle = Duration(milliseconds: 100);
const _maxPieces = 4;
const _maxPiecePixels = 1200000;
const _maxFailed = 3;
const _pixelsWait = Duration(seconds: 1);

/// Takes the pictures.
class Camera {
  /// Of what the app draws, for [_recorder]. [whenTooMuch]: it weighs too much on this device.
  Camera(this._recorder, this._device, this._now, {required this.whenTooMuch, Pace? pace}) : pace = pace ?? Pace();

  final Recorder _recorder;
  final ScreenDevice _device;
  final int Function() _now;

  /// It weighs too much on this device.
  final void Function() whenTooMuch;

  /// How often.
  final Pace pace;
  late final Averages _averages = Averages(want, onSpent: (ms) { pace.spent(other: ms); stdout.writeln('FITA_PACE average other=$ms'); });
  late final Reader _reader = Reader(_averages);
  late final Fingers _fingers = Fingers(now: _now, down: _down, tapped: _tapped);
  final _clock = Stopwatch()..start();

  int _turn = 0; // grows with each screen: a picture that took too long is not of the next one
  int _frames = 0;
  Scene? _seen;
  int _seenAt = -1; // which frame it is of
  Int32List? _last; // the blocks that were last drawn
  Duration _next = Duration.zero;
  Timer? _timer;
  bool _isWanted = false;
  bool _isDue = false;
  bool _isBusy = false;
  bool _isAway = false;
  bool _isClosed = false;
  int _failed = 0; // in a row

  /// Starts looking.
  void start() {
    _fingers.start();
    _follow();
    want();
  }

  /// Looks no more.
  void close() {
    _isClosed = true;
    _timer?.cancel();
    _fingers.stop();
    _seen = null;
  }

  /// Another screen, or another visit, is in front.
  void turn() {
    _turn++;
    _last = null;
    want();
  }

  /// Whether the app is out of the front: what it draws on the way back may still be of the visit that ended.
  set isAway(bool isAway) {
    _isAway = isAway;
    if (!isAway) want();
  }

  // asks for the end of the next frame, without asking for a frame
  void _follow() => SchedulerBinding.instance.addPostFrameCallback((_) {
    if (_isClosed) return;
    _frames++;
    _follow();
    want();
    if (_isDue) _take();
  });

  /// Something changed: there will be a picture, when it is time.
  void want() {
    if (_isClosed) return;
    _isWanted = true;
    if (_timer != null || _isDue || _isBusy) return;
    var wait = _next - _clock.elapsed;
    if (wait < _settle) wait = _settle;
    final owed = pace.owed;
    if (wait < owed) wait = owed;
stdout.writeln('FITA_PACE now=${_now()} wait=${wait.inMilliseconds} owed=${owed.inMilliseconds} turn=$_turn');
    _timer = Timer(wait, () {
      _timer = null;
      _isDue = true;
      // in the middle of a change, the tree is not whole: right after the frame that is on its way, it is
      if (!SchedulerBinding.instance.hasScheduledFrame) _take();
    });
  }

  static RenderView? get _view {
    final views = RendererBinding.instance.renderViews;
    final main = ui.PlatformDispatcher.instance.implicitView;
    return views.where((v) => v.flutterView == main).firstOrNull ?? views.firstOrNull;
  }

  void _take() {
    _isDue = false;
    final now = _now();
stdout.writeln('FITA_PACE take now=$now on=${_recorder.isOn(now)} paused=${pace.isPaused} turn=$_turn');
    final wall = Stopwatch()..start();
    if (_isAway) return;
    if (!_recorder.isOn(now) || pace.isPaused) {
      _next = _clock.elapsed + pace.interval;
      // Not yet, right after a screen that is not recorded: what is on this one is still to be taken. And a hot device
      // is asked again.
      if (pace.isPaused || _recorder.isOn(now + pace.interval.inMilliseconds)) want();
      if (pace.isPaused) pace.isPaused = false;
      return;
    }
    _isWanted = false;
    final from = cpu();
    try {
      final view = _view;
      if (view == null) return;
      final scene = _read(view);
      final (:width, :height) = pictureSize(view.size, view.flutterView.devicePixelRatio);
      final scale = width / view.size.width;
      final blocks = drawingOf(scene.blocks, scale);
      final pieces = _pixelsOf(view, scene.blocks, scale);
      final onMain = cpu() - from;
stdout.writeln('FITA_PACE read cpu=$onMain wall=${wall.elapsedMicroseconds / 1000} blocks=${blocks.length} pieces=${pieces.length}');
      _next = _clock.elapsed + pace.interval;
      if (pieces.isEmpty && !_recorder.isBlank && listEquals(blocks, _last)) return pace.took(onMain, 0);
      _last = blocks;
      _isBusy = true;
      unawaited(_develop(width, height, blocks, pieces, view.size, now, onMain));
    } catch (_) {
      // this one is lost: the app does not notice, and there will be another
      pace.spent(onMain: cpu() - from);
      _lost();
    }
  }

  void _lost() {
    _last = null;
    _next = _clock.elapsed + pace.interval;
    if (++_failed <= _maxFailed) want();
  }

  Scene _read(RenderView view) {
    _seenAt = _frames;
    return _seen = _reader.read(view);
  }

  // What the app shows, from the drawing of that piece alone, asked in the same instant as the tree was read: both are of
  // the same frame.
  static List<({int index, Future<ui.Image> image})> _pixelsOf(RenderView view, List<Block> blocks, double scale) {
    final out = <({int index, Future<ui.Image> image})>[];
    var room = _maxPiecePixels;
    for (final (index, b) in blocks.indexed) {
      final piece = b.piece;
      if (piece == null || out.length >= _maxPieces) continue;
      final toScreen = piece.getTransformTo(view.child);
      final toPiece = Matrix4.tryInvert(toScreen);
      if (toPiece == null) continue;
      room -= (b.area.width * b.area.height * scale * scale).round();
      if (room < 0) break;
      final image = piece.pixels(MatrixUtils.transformRect(toPiece, b.area), scale * toScreen.storage[0]);
      if (image != null) out.add((index: index, image: image));
    }
    return out;
  }

  Future<void> _develop(
    int width,
    int height,
    Int32List blocks,
    List<({int index, Future<ui.Image> image})> shown,
    ui.Size size,
    int at,
    double onMain,
  ) async {
    final turn = _turn;
    var isCounted = false;
    try {
      final pieces = <Piece>[];
      final copying = Stopwatch()..start();
      for (final (:index, :image) in shown) {
        final piece = await _bytesOf(index, image);
        if (piece != null) pieces.add(piece);
      }
      // with the engine's wait for its turn: rather too much than too little
      if (shown.isNotEmpty) pace.spent(other: copying.elapsedMicroseconds / 1000);
stdout.writeln('FITA_PACE copying other=${copying.elapsedMilliseconds} pieces=${shown.length}');
      if (_isClosed || turn != _turn) return;
      final asking = cpu();
      final answer = _device.draw(width, height, blocks, pieces, always: _recorder.isBlank);
      pace.spent(onMain: cpu() - asking);
stdout.writeln('FITA_PACE asking cpu=${cpu() - asking}');
      final drawn = await answer;
      _failed = 0;
      isCounted = true;
      pace
        ..device(isCalm: drawn.isCalm, isHot: drawn.isHot)
        ..took(onMain, drawn.workMs);
stdout.writeln('FITA_PACE drawn now=${_now()} work=${drawn.workMs} file=${drawn.picture != null} same=${turn == _turn}');
      final picture = drawn.picture;
      if (_isClosed || turn != _turn) return;
      if (picture != null) {
        final keeping = cpu();
        _recorder.frame(picture, size.width.round(), size.height.round(), at);
        pace.spent(onMain: cpu() - keeping);
stdout.writeln('FITA_PACE keeping cpu=${cpu() - keeping}');
      }
      if (pace.isOver) whenTooMuch();
    } catch (_) {
      _lost();
    } finally {
      if (!isCounted) pace.spent(onMain: onMain);
      _isBusy = false;
      if (_isWanted) want();
    }
  }

  static Future<Piece?> _bytesOf(int index, Future<ui.Image> image) async {
    try {
      final it = await image.timeout(_pixelsWait);
      final data = await it.toByteData();
      final (width, height) = (it.width, it.height);
      it.dispose();
      return data == null ? null : (index: index, width: width, height: height, pixels: data.buffer.asUint8List());
    } catch (_) {
      return null; // it is a block, as the others
    }
  }

  // ----- the fingers -----

  bool _down(ui.Offset at) {
    if (_isClosed || _isAway || !_recorder.isOn(_now())) return false;
    // a keypad may have just appeared: without knowing, the place is not told
    if (_seenAt != _frames || _seen == null) {
      final view = _view;
      if (view == null || !pace.isLight) return false;
      final from = cpu();
      _read(view);
      pace.spent(onMain: cpu() - from);
    }
    return _seen!.mayTell(at.dx, at.dy);
  }

  void _tapped(ui.Offset at, int since) {
    final size = _seen?.screen.size;
    if (size == null) return;
    final turn = _turn;
    unawaited(
      _device.isSecret().then((isSecret) {
        if (isSecret || _isClosed || turn != _turn) return;
        _recorder.touch(at.dx.round(), at.dy.round(), size.width.round(), size.height.round(), since);
      }),
    );
  }
}

/// The size of the picture of a screen of this [size] in points, in pixels: never more than the screen itself has.
({int width, int height}) pictureSize(ui.Size size, double devicePixelRatio) {
  final width = size.width * devicePixelRatio;
  final height = size.height * devicePixelRatio;
  final scale = [1.0, _width / width, _maxSide / max(width, height), sqrt(_maxPixels / (width * height))].reduce(min);
  return (width: max(1, (width * scale).floor()), height: max(1, (height * scale).floor()));
}

/// The [blocks] as the native side draws them ([ScreenDevice.draw]).
Int32List drawingOf(List<Block> blocks, double scale) {
  final colours = coloursOf(blocks);
  final out = Int32List(blocks.length * 6);
  for (final (i, b) in blocks.indexed) {
    // what is behind a covered one, at its corners, could be of the user's
    final isRound = b.kind == Kind.ink;
    out.setAll(i * 6, [
      (b.area.left * scale).round(),
      (b.area.top * scale).round(),
      (b.area.right * scale).round(),
      (b.area.bottom * scale).round(),
      colours[i],
      if (isRound) 1 else 0,
    ]);
  }
  return out;
}
