// What the SDK catches by itself from Flutter: the error nobody handled, the app's launch, and the way to the
// background and back. Each hook keeps what was already there, calls it too and leaves in `close`. `print` belongs
// to the `Fita.init` zone, and the screens, to `FitaNavigatorObserver`.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'client.dart';
import 'options.dart';

/// Installs the hooks of [client] in the app.
void installHooks(Client client, FitaOptions options) {
  if (options.captureErrors) {
    _catchFlutterErrors(client);
    _catchUnhandledErrors(client);
  }
  _watchLifecycle(client);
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

void _watchLifecycle(Client client) {
  final binding = WidgetsBinding.instance;
  final lifecycle = _Lifecycle(client);
  binding.addObserver(lifecycle);
  client.onClose(() => binding.removeObserver(lifecycle));
  unawaited(binding.waitUntilFirstFrameRasterized.then((_) => client.firstFrame()));
}

class _Lifecycle with WidgetsBindingObserver {
  _Lifecycle(this._client);

  final Client _client;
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
        unawaited(_client.background());
      case AppLifecycleState.inactive:
        break;
    }
  }
}
