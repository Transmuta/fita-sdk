// What the app says of a piece of the screen.

import 'dart:ui' as ui show Image;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Shows this piece of the screen as it is in the session recording, with what is in it: only for what is the same for
/// every user. What is typed or picked in it, a web page and a video stay covered.
///
/// ```dart
/// FitaShow(child: Image.asset('logo.png'))
/// ```
class FitaShow extends SingleChildRenderObjectWidget {
  /// Shows its child in the session recording.
  const FitaShow({super.key, super.child});

  @override
  RenderShow createRenderObject(BuildContext context) => RenderShow();
}

/// Covers this piece of the screen whole in the session recording, with not even its shapes: also inside a [FitaShow].
/// For what changes its look because of what the user answered (the colour of a card, an image).
class FitaCover extends SingleChildRenderObjectWidget {
  /// Covers its child in the session recording.
  const FitaCover({super.key, super.child});

  @override
  RenderCover createRenderObject(BuildContext context) => RenderCover();
}

/// Of a [FitaShow].
class RenderShow extends RenderRepaintBoundary {
  /// The pixels of [area], in its own points, as they were last painted. Only what is in this piece is in them, and never
  /// what is over it.
  Future<ui.Image>? pixels(Rect area, double pixelRatio) => switch (layer) {
    final OffsetLayer own when own.attached => own.toImage(area, pixelRatio: pixelRatio),
    _ => null,
  };
}

/// Of a [FitaCover].
class RenderCover extends RenderProxyBox {}
