// The colour of each image: the average of it, in few tones, so that what is in the middle hardly moves it. It is worked
// out once for each image, by the engine, from a copy with a few points; until it is known, the image is grey.

import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

const _side = 8;
const _atOnce = 8;
const _maxKept = 200;

/// The colours of the images.
class Averages {
  /// [onKnown]: one more colour is known, and the picture may be taken again. [onSpent]: what it took, in ms.
  Averages(this.onKnown, {this.onSpent});

  /// One more colour is known.
  final void Function() onKnown;

  /// What it took, in ms, with what the engine waited for.
  final void Function(double ms)? onSpent;
  final _ofImage = Expando<int>();
  final _ofProvider = <Object, int>{};
  int _busy = 0;

  /// The average of [image], in ARGB, or 0 when it is not known yet.
  int of(ui.Image image) {
    final known = _ofImage[image];
    if (known != null) return known;
    if (_busy >= _atOnce) return 0;
    _ofImage[image] = 0;
    // the app may let go of its own at any time
    unawaited(_measure(image.clone(), (colour) => _ofImage[image] = colour));
    return 0;
  }

  /// The average of what a decoration shows. Only of what is already loaded: nothing is downloaded for this.
  int ofProvider(ImageProvider<Object> provider) {
    Object? found;
    unawaited(provider.obtainKey(ImageConfiguration.empty).then((key) => found = key, onError: (Object _) => null));
    final key = found; // most of them know it right away
    if (key == null) return 0;
    final known = _ofProvider[key];
    if (known != null) return known;
    final cache = PaintingBinding.instance.imageCache;
    if (_busy >= _atOnce || !cache.statusForKey(key).keepAlive) return 0;
    if (_ofProvider.length >= _maxKept) _ofProvider.clear();
    final stream = provider.resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    listener = ImageStreamListener((info, _) {
      stream.removeListener(listener);
      if (_ofProvider.containsKey(key)) return info.dispose();
      _ofProvider[key] = 0;
      final image = info.image.clone();
      info.dispose();
      unawaited(_measure(image, (colour) => _ofProvider[key] = colour));
    }, onError: (_, _) {});
    stream.addListener(listener);
    return _ofProvider[key] ?? 0;
  }

  Future<void> _measure(ui.Image image, void Function(int colour) tell) async {
    _busy++;
    final watch = Stopwatch()..start();
    try {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawImageRect(
        image,
        ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
        const ui.Rect.fromLTWH(0, 0, _side * 1.0, _side * 1.0),
        ui.Paint()..filterQuality = ui.FilterQuality.medium,
      );
      final picture = recorder.endRecording();
      final small = await picture.toImage(_side, _side);
      picture.dispose();
      final bytes = await small.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
      small.dispose();
      if (bytes == null) return;
      tell(averageOf(bytes.buffer.asUint8List()));
      onKnown();
    } catch (_) {
      // it stays grey
    } finally {
      image.dispose();
      _busy--;
      onSpent?.call(watch.elapsedMicroseconds / 1000);
    }
  }
}

/// The average of these RGBA points, in 16 tones for each channel; 0 when nothing is to be seen in them.
int averageOf(List<int> rgba) {
  var red = 0, green = 0, blue = 0, seen = 0;
  for (var i = 0; i + 3 < rgba.length; i += 4) {
    final alpha = rgba[i + 3];
    red += rgba[i] * alpha;
    green += rgba[i + 1] * alpha;
    blue += rgba[i + 2] * alpha;
    seen += alpha;
  }
  if (seen == 0) return 0;
  int tone(int sum) => sum ~/ seen ~/ 16 * 17;
  return 0xff000000 | tone(red) << 16 | tone(green) << 8 | tone(blue);
}
