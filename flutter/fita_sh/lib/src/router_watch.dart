// When a navigation of a `Router` began (go_router, or any other whose navigations go through its
// `RouteInformationProvider`). Flutter only tells the `Navigator`'s observer of its pages in the middle of the build,
// when the tap is gone. The provider tells it at the tap (`go`, `push`, a link from the system), before the redirects.
//
// It also tells of what brings no page: one that was refused, one to a tab that was already there, a `refresh`. So what
// it says is only good for the next frame, where a `Router` that has its answer builds the page. What takes longer (a
// redirect that asks a server, a question to the user before leaving) cannot be told from another navigation, and has no
// beginning.

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// A moment: the time of day, in ms since 1970, and the one of a clock that never goes back.
typedef Moment = ({int at, Duration clock});

/// Watches the `Router` that the screens are in.
class RouterWatch {
  /// [_now] is the present, or `null` when nothing is measured.
  RouterWatch(this._now);

  final Moment? Function() _now;

  Element? _router;
  RouteInformationProvider? _provider;
  Moment? _asked;

  /// When the navigation that this build answers began, or `null` when that is not known.
  Moment? get beginning => _asked;

  /// Finds the `Router` above [context], if it is not already watching one that is on the screen.
  void find(BuildContext? context) {
    final known = _router;
    if (known != null && known.mounted && _providerOf(known.widget) == _provider) return;
    detach();
    context?.visitAncestorElements((element) {
      if (element.widget is! Router<Object?>) return true;
      final provider = _providerOf(element.widget);
      if (provider != null) {
        _router = element;
        _provider = provider..addListener(_onAsked);
      }
      return false;
    });
  }

  static RouteInformationProvider? _providerOf(Widget widget) =>
      widget is Router<Object?> ? widget.routeInformationProvider : null;

  /// What was asked has nothing to do with what comes next.
  void forget() => _asked = null;

  /// The app left the screen. A `Router` that is gone is let go: with a listener, its provider would still answer for
  /// the links the system opens.
  void rest() {
    forget();
    if (!(_router?.mounted ?? false)) detach();
  }

  /// Watches nothing more.
  void detach() {
    _provider?.removeListener(_onAsked);
    _router = null;
    _provider = null;
    forget();
  }

  void _onAsked() {
    final binding = WidgetsBinding.instance;
    final state = binding.lifecycleState;
    // in the middle of a build, or with the app on its way back to the screen, something else is in the time too
    if (binding.schedulerPhase == SchedulerPhase.persistentCallbacks ||
        (state != null && state != AppLifecycleState.resumed)) {
      return forget();
    }
    // another one before the first was drawn is the same wait
    if (_asked != null) return;
    final asked = _asked = _now();
    if (asked == null) return;
    binding
      ..addPostFrameCallback((_) {
        if (_asked == asked) forget();
      })
      // a navigation that led nowhere may bring no frame, and would be waiting for the next one
      ..scheduleFrame();
  }
}
