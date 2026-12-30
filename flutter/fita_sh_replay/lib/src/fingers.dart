// Where a finger comes down on the app, and goes up again without having moved. It only listens: the app gets everything
// as it would without the SDK.

import 'package:flutter/gestures.dart';

/// Follows the fingers.
class Fingers {
  /// [down] says whether the place may be told, and then [tapped] gets it when the finger is up, with when it came down.
  Fingers({required this.now, required this.down, required this.tapped});

  /// The time of day, in ms.
  final int Function() now;

  /// A finger came down here, in points.
  final bool Function(Offset at) down;

  /// It is up.
  final void Function(Offset at, int since) tapped;

  final Set<int> _on = {};
  Offset _from = Offset.zero;
  int _since = 0;
  int? _tap;

  /// Starts listening.
  void start() => GestureBinding.instance.pointerRouter.addGlobalRoute(_see);

  /// Listens no more.
  void stop() => GestureBinding.instance.pointerRouter.removeGlobalRoute(_see);

  void _see(PointerEvent event) {
    try {
      switch (event) {
        case PointerDownEvent():
          _on.add(event.pointer);
          _tap = null;
          _from = event.position;
          _since = now();
          if (_on.length == 1 && down(_from)) _tap = event.pointer;
        case PointerMoveEvent() when event.pointer == _tap:
          if ((event.position - _from).distance > kTouchSlop) _tap = null;
        case PointerUpEvent():
          _on.remove(event.pointer);
          final isTap = event.pointer == _tap;
          _tap = null;
          if (isTap) tapped(_from, _since);
        case PointerCancelEvent():
          _on.remove(event.pointer);
          _tap = null;
        default:
      }
    } catch (_) {
      _tap = null; // never takes the app down
    }
  }
}
