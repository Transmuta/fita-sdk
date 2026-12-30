// What the SDK catches by itself from Flutter: the error nobody handled, the app's launch, and the way to the
// background and back. Each hook keeps what was already there, calls it too and leaves in `close`. `print` belongs
// to the `Fita.init` zone, and the screens, to `FitaNavigatorObserver`.

import 'dart:async';
import 'dart:math';
import 'dart:ui' show FramePhase;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart' show TimingsCallback;
import 'package:flutter/widgets.dart';

import 'client.dart';
import 'drawing.dart';
import 'options.dart';

/// Installs the hooks of [client] in the app. Returns who measures the screens of the `Navigator`.
Drawing installHooks(Client client, FitaOptions options) {
  if (options.captureErrors) {
    _catchFlutterErrors(client);
    _catchUnhandledErrors(client);
  }
  final drawing = Drawing(client);
  client.onClose(drawing.close);
  _watchLifecycle(client, drawing);
  _watchFirstFrame(client);
  return drawing;
}

// the error from inside Flutter (the build, the layout, a gesture)
void _catchFlutterErrors(Client client) {
  final previous = FlutterError.onError;
  void onError(FlutterErrorDetails details) {
    if (!details.silent) client.uncaught(details.exception, details.stack, 'FlutterError');
    (previous ?? FlutterError.presentError)(details);
  }

  FlutterError.onError = onError;
  client.onClose(() {
    // if someone chained on later, the hook stays, and does nothing anymore
    if (FlutterError.onError == onError) FlutterError.onError = previous;
  });
}

// the error that escaped from the rest of the app's code
void _catchUnhandledErrors(Client client) {
  final dispatcher = PlatformDispatcher.instance;
  final previous = dispatcher.onError;
  bool onError(Object error, StackTrace stack) {
    client.uncaught(error, stack, 'PlatformDispatcher.onError');
    // whoever was already there decides; with nobody, Flutter writes the error as it would without the SDK
    return previous?.call(error, stack) ?? false;
  }

  dispatcher.onError = onError;
  client.onClose(() {
    if (dispatcher.onError == onError) dispatcher.onError = previous;
  });
}

void _watchLifecycle(Client client, Drawing drawing) {
  final binding = WidgetsBinding.instance;
  final lifecycle = _Lifecycle(client, drawing);
  binding.addObserver(lifecycle);
  client.onClose(() => binding.removeObserver(lifecycle));
  unawaited(binding.waitUntilFirstFrameRasterized.then((_) => client.firstFrame()));
}

// when the first frame was really on the screen: whoever waits for it is only told when the app's code lets go
void _watchFirstFrame(Client client) {
  final binding = WidgetsBinding.instance;
  if (binding.firstFrameRasterized) return client.drawn(null);
  late final TimingsCallback onTimings;
  var isWaiting = true;
  void rest() {
    if (isWaiting) binding.removeTimingsCallback(onTimings);
    isWaiting = false;
  }

  onTimings = (timings) {
    rest();
    final at = timings.first.timestampInMicroseconds(FramePhase.rasterFinishWallTime);
    client.drawn(Duration(microseconds: max(0, DateTime.now().microsecondsSinceEpoch - at)));
  };
  binding.addTimingsCallback(onTimings);
  client.onClose(rest);
}

class _Lifecycle with WidgetsBindingObserver {
  _Lifecycle(this._client, this._drawing);

  final Client _client;
  final Drawing _drawing;
  bool _away = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        if (!_away) return;
        _away = false;
        _client.foreground();
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        // on the way to the background, Flutter goes through more than one of these
        if (_away) return;
        _away = true;
        _drawing.cancel();
        unawaited(_client.background());
      case AppLifecycleState.inactive:
        break;
    }
  }
}
