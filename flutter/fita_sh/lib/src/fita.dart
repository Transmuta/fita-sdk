// What the app calls: `Fita`, with the functions of a single client, and the `Navigator` observer. The work is in
// `client.dart`; here are the `init` zone, which catches `print`, and what belongs to Flutter.

import 'dart:async';

import 'package:flutter/widgets.dart';

import 'channel_device.dart';
import 'client.dart';
import 'config.dart';
import 'drawing.dart';
import 'hooks.dart';
import 'options.dart';
import 'replays.dart';
import 'request.dart';
import 'stack.dart' show withoutCaller;

// The --dart-define constants, which win over the code (like environment variables on the server).
// They have to be read as const to work in the compiled app.
const _defines = <String, String>{
  'FITA_KEY': String.fromEnvironment('FITA_KEY'),
  'FITA_HOST': String.fromEnvironment('FITA_HOST'),
  'FITA_ENV': String.fromEnvironment('FITA_ENV'),
  'FITA_RELEASE': String.fromEnvironment('FITA_RELEASE'),
  'FITA_SERVICE': String.fromEnvironment('FITA_SERVICE'),
  'FITA_LOG_LEVEL': String.fromEnvironment('FITA_LOG_LEVEL'),
  'FITA_ENABLED': String.fromEnvironment('FITA_ENABLED'),
};

/// The Fita SDK for Flutter (https://fita.sh/docs/sdk): Analytics, errors, crashes, logs and Flags,
/// with the project's **public** key.
///
/// ```dart
/// Future<void> main() async {
///   await Fita.init(key: 'fita_br_pub_…', appRunner: () => runApp(const ShopApp()));
/// }
///
/// MaterialApp(navigatorObservers: [Fita.observer], …)
///
/// Fita.identify(user.id, email: user.email);
/// if (Fita.flag('pix-installments', false)) showPixInstallments();
/// Fita.track('purchased', {'revenue': 129.9, 'order': 88231});
/// ```
///
/// By itself, after `init`: the screen viewed (through the [observer] on the `Navigator`), the app's launch with
/// the startup time, the error nobody handled (`FlutterError.onError` and `PlatformDispatcher.onError`, chained
/// to the ones already there), `print` and `debugPrint` as logs, and, through the Android and iOS SDKs that come
/// inside the package, crashes in the native part and the main thread being stuck. Without internet, what the SDK
/// sends waits on the device (up to 5 MB, for up to 24 h).
///
/// No call here throws an error into the app: without `init`, with the wrong key or after `close`, they do
/// nothing. Only flags still answer after `close`, with the last answer that arrived.
abstract final class Fita {
  /// The SDK's version.
  static const version = sdkVersion;

  static Client? _client;
  static Drawing? _drawing;
  static bool _starting = false;

  /// The observer of the main `Navigator`: each named route that appears becomes a screen view
  /// (`RouteSettings(name: '/checkout')` is the screen `/checkout`). Dialogs and menus do not count. For a second
  /// `Navigator`, use a `FitaNavigatorObserver()` of its own.
  static final NavigatorObserver observer = FitaNavigatorObserver();

  /// Turns the SDK on with the project's public key. With [appRunner], it runs the app inside the SDK's zone,
  /// which catches `print` and `debugPrint`: call it before anything else in `main`.
  static Future<void> init({
    String? key,
    FitaOptions options = const FitaOptions(),
    FutureOr<void> Function()? appRunner,
  }) async {
    if (appRunner == null || !options.capturePrint) {
      try {
        WidgetsFlutterBinding.ensureInitialized();
      } catch (_) {
        // without Flutter (a pure Dart test): carries on without the hooks
      }
      await _start(key, options);
      if (appRunner != null) await appRunner();
      return;
    }
    final done = Completer<void>();
    unawaited(
      runZoned(() async {
        try {
          WidgetsFlutterBinding.ensureInitialized();
          await _start(key, options);
        } finally {
          try {
            await appRunner();
          } finally {
            if (!done.isCompleted) done.complete();
          }
        }
      }, zoneSpecification: const ZoneSpecification(print: _print)),
    );
    return done.future;
  }

  static void _print(Zone self, ZoneDelegate parent, Zone zone, String line) {
    parent.print(zone, line);
    _client?.printed(line);
  }

  static Future<void> _start(String? key, FitaOptions options) async {
    try {
      if (_client != null || _starting) {
        _client?.warnTwice();
        return;
      }
      _starting = true;
      final c = debugClient?.call() ?? Client(device: ChannelDevice(), environment: _defines);
      _client = c;
      if (await c.init(key, options)) _drawing = installHooks(c, options);
    } catch (_) {
      // init never takes the app down (without Flutter, in a pure Dart test, only the hooks are left out)
    } finally {
      _starting = false;
    }
  }

  /// For the tests: where the warning of a call before `init` goes. Past the app's zone, or it would become a log.
  @visibleForTesting
  static void Function(String line) debugWarn = Zone.root.print;

  // whether a call before init has already been warned about
  static bool _early = false;

  // The client, for the call of the app's named [what]. Before `init` finishes, what the call gives is lost: it warns,
  // once.
  static Client? _use(String what) {
    final client = _client;
    if (!_early && (client?.isStarting ?? Config.isEnabled(const FitaOptions(), _defines))) {
      _early = true;
      debugWarn(
        '[fita] $what was called before Fita.init finished: until then, nothing is sent and flags answer the fallback. '
        'Call it first in main, with the app in appRunner or after an await.',
      );
    }
    return client;
  }

  /// A `debug` log. The [fields] are a map; an error in place of them goes as `error`.
  static void debug(String message, [Object? fields]) => _use('Fita.debug')?.log('debug', message, fields);

  /// An `info` log. The [fields] are a map; an error in place of them goes as `error`.
  static void info(String message, [Object? fields]) => _use('Fita.info')?.log('info', message, fields);

  /// A `warn` log. The [fields] are a map; an error in place of them goes as `error`.
  static void warn(String message, [Object? fields]) => _use('Fita.warn')?.log('warn', message, fields);

  /// An `error` log. The [fields] are a map; an error in place of them goes as `error`, with its cause and its code:
  /// `Fita.error('payment failed', e)`.
  static void error(String message, [Object? fields]) => _use('Fita.error')?.log('error', message, fields);

  /// Sends a handled error, with the chain of causes (the error's `cause` field, if it has one), the errors inside it
  /// and the stack. Returns the event's id (the same one Fita shows), or `null`. The same error goes only once.
  // never inlined: the stack taken here starts in this function, a single line, which is removed from it
  @pragma('vm:never-inline')
  static String? captureError(Object? error, {StackTrace? stackTrace, Map<String, Object?>? fields}) =>
      _use('Fita.captureError')?.captureError(error, stackTrace ?? withoutCaller(StackTrace.current), fields);

  /// Says who the user is, with the [email] and the [company]: the device's anonymous history becomes theirs, and
  /// the flags are fetched again for them. The email arrives masked in Fita. The [id] is a text or a number; with
  /// nobody signed in (`null`), nothing goes.
  ///
  /// The [properties] (`{'plan': 'pro'}`: texts, numbers and booleans) only decide flags; the ones named in
  /// `keepProperties` are also kept in Fita, on the person's page.
  static void identify(Object? id, {String? email, String? company, Map<String, Object?>? properties}) =>
      _use('Fita.identify')?.identify(id, email: email, company: company, properties: properties);

  /// An event of the app's own. The `revenue` property, in reais, becomes revenue.
  static void track(String event, [Map<String, Object?>? properties]) => _use('Fita.track')?.track(event, properties);

  /// A screen view, for what does not go through the `Navigator` (a tab, a step of a form).
  static void screen(String name) => _use('Fita.screen')?.screen(name);

  /// On/off. Answers right away, with the user's flags; before them, the [fallback].
  static bool flag(String name, bool fallback) => _use('Fita.flag')?.flag(name, fallback) ?? fallback;

  /// The variant or the configuration value. Before the flags, the [fallback].
  static String variant(String name, String fallback) => _use('Fita.variant')?.variant(name, fallback) ?? fallback;

  /// `true` releases Analytics (for an app that started with `consent: FitaConsent.pending`); `false` holds it
  /// again and deletes the device's id, the visit and the saved flags from the device.
  static void consent(bool granted) => _use('Fita.consent')?.consent(granted);

  /// Waits for the user's flags for up to [timeout] (1 s). `true` if they arrived.
  static Future<bool> ready([Duration timeout = const Duration(seconds: 1)]) async =>
      await _client?.ready(timeout) ?? false;

  /// The `traceparent` header for a request to the app's API, if the address is in `tracePropagationTargets`;
  /// `null` for the others.
  static String? traceparent(Uri url) => _client?.traceparent(url);

  /// A request the app is about to make: its `traceparent`, as in [Fita.traceparent], and how to say how it ended, so
  /// that it can be found in Fita's Traces, also when it never reached the server. With the device's traces off in Fita,
  /// it only gives the header.
  ///
  /// ```dart
  /// final request = Fita.request('GET', url);
  /// final header = request.traceparent;
  /// try {
  ///   final response = await http.get(url, headers: {'traceparent': ?header});
  ///   request.answered(response.statusCode);
  /// } catch (e) {
  ///   request.failed(e);
  ///   rethrow;
  /// }
  /// ```
  static FitaRequest request(String method, Uri url) => _client?.request(method, url) ?? FitaRequest(null, null);

  /// Sends what is in the queue and waits for up to [timeout] (2 s). `true` if everything was sent.
  static Future<bool> flush([Duration timeout = const Duration(seconds: 2)]) async =>
      await _client?.flush(timeout) ?? false;

  /// `flush` for up to [timeout] (2 s) and turns off: after it, only flags answer, with the last answer that
  /// arrived. What was not sent stays on the device, for the next time the app turns the SDK on.
  static Future<bool> close([Duration timeout = const Duration(seconds: 2)]) async =>
      await _client?.close(timeout) ?? true;

  /// For the tests: the client the next `init` uses, with a fake device and a fake network.
  @visibleForTesting
  static Client Function()? debugClient;

  /// For the tests: forgets the client, so that the next `init` turns on another one.
  @visibleForTesting
  static void debugReset() {
    _client = null;
    _drawing = null;
    _early = false;
  }

  /// The client that is on, for [FitaBridge] and the tests.
  @visibleForTesting
  static Client? get current => _client;
}

/// Fita's own packages (`fita_sh_logging`…) use this; it is not for the app.
abstract final class FitaBridge {
  /// A log that came from another logging system, with its name in `logger`. The message can be the object the app
  /// passed: a map or a list becomes text here, without what cannot go out.
  static void log(String level, Object? message, Map<String, Object?>? fields, String logger) =>
      Fita._use('a logger attached to Fita')?.log(level, message, fields, logger);

  /// An error that came from another logging system, not handled by the app.
  static String? captureError(Object error, StackTrace? stackTrace, Map<String, Object?>? fields) =>
      Fita.current?.captureError(error, stackTrace, fields);

  /// Hands the session recording over to [listener]. `null` with the SDK off, or when nothing is sent.
  static ReplayLink? onReplay(ReplayListener listener) => Fita._client?.onReplay(listener);
}

/// Counts the screens of a `Navigator`: each named page route becomes a screen view. [Fita.observer] is already
/// one; create another only for a second `Navigator`.
class FitaNavigatorObserver extends NavigatorObserver {
  void _show(Route<dynamic>? route) {
    try {
      // a dialog, a menu and a bottom sheet are not screens: the screen is still the one underneath
      if (route is! PageRoute) return;
      final name = route.settings.name;
      if (name == null || name.isEmpty) return;
      Fita.current?.screen(name);
    } catch (_) {
      // navigation never breaks because of the SDK
    }
  }

  // the time until its first drawing, when the navigation is what brought it
  void _measure(Route<dynamic>? route, {bool isFirst = false}) {
    try {
      if (route is! PageRoute) return;
      final name = route.settings.name;
      if (name == null || name.isEmpty) return Fita._drawing?.unnamed();
      Fita._drawing?.brought(route, isFirst: isFirst);
    } catch (_) {
      // navigation never breaks because of the SDK
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _show(route);
    _measure(route, isFirst: previousRoute == null);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    _show(newRoute);
    if (newRoute != null && newRoute.isCurrent) _measure(newRoute);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _show(previousRoute);
    // under a dialog, and under the page the user is dragging away, the screen was already there
    if (route is! PageRoute || !route.opaque) return;
    // the page's own navigator: a shell of go_router hands over the pages of the ones inside it
    if ((route.navigator ?? navigator)?.userGestureInProgress ?? false) return Fita._drawing?.cancel();
    _measure(previousRoute);
  }
}
