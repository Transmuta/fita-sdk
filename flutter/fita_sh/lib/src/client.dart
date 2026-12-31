// A Fita client in the app, with contract 1 and the public key. `Fita` exports the functions of a single one;
// the tests create their own, with a fake `Device` and a fake `Transport`. Nothing here touches Flutter: what
// belongs to the device comes through `Device`, and the hooks (the screens, the unhandled error, the app in the
// foreground and in the background) call the methods here.
//
// This is where the life cycle lives (`init`, the foreground and the background, `flush` and `close`), and the
// entry point of each call. The work is done by the parts that `init` builds, each one in its own file.
//
// The rules that apply to everything, the same as in the Android and iOS SDKs:
//
// - **it never takes the app down.** Every public call swallows its own error (`guard.dart`), and an internal
//   error becomes a warning on the console. Without internet, the app carries on as usual, and flags answer with
//   the last saved answer or with the `fallback`;
// - **the secret key is rejected** (`config.dart`): it gives access to the project's data and cannot be in an
//   app, which anyone can open;
// - **consent:** with `FitaConsent.pending`, nothing from Analytics goes out and nothing that identifies the
//   device is written to it until `consent(true)`. Errors and logs always go out;
// - **nothing goes out without redaction** (`redact.dart`), which runs after `beforeSend`.

import 'dart:async';
import 'dart:io';

import 'analytics.dart';
import 'capture.dart';
import 'config.dart';
import 'device.dart';
import 'flags.dart';
import 'guard.dart';
import 'lanes.dart';
import 'logs.dart';
import 'options.dart';
import 'outbox.dart';
import 'person.dart';
import 'replays.dart';
import 'request.dart';
import 'safe.dart';
import 'scope.dart';
import 'settings.dart';
import 'store.dart';
import 'targets.dart';
import 'traces.dart' show headerOf, newIds;
import 'tracing.dart';
import 'transport.dart';
import 'visit.dart';

/// The SDK's version. It lives in this file because this is where publishing checks that it matches the tag.
const sdkVersion = '0.2.0';

/// The `User-Agent` of the requests.
const userAgent = 'fita-sh-flutter/$sdkVersion';

/// The `sdk` of the error's envelope.
const sdkInfo = <String, Object?>{'name': 'fita-sh.flutter', 'version': sdkVersion};

// Above this, it was not a launch: the process already existed (the system created it before, or the app sat idle).
const _longestStart = Duration(minutes: 1);

/// The client.
class Client {
  /// A client, with the device, the network, the time of day ([now]), a [clock] that never goes back and the `--dart-define` constants.
  Client({
    required Device device,
    Transport? transport,
    int Function()? now,
    Duration Function()? clock,
    Map<String, String> environment = const {},
  }) : this._(
         device,
         transport ?? HttpTransport(),
         now ?? (() => DateTime.now().millisecondsSinceEpoch),
         clock ?? _running(),
         environment,
       );

  Client._(this._device, this._transport, this._now, this._clock, this._environment) : _guard = Guard(_device, _now);

  final Device _device;
  final Transport _transport;
  final int Function() _now;
  final Duration Function() _clock;
  final Map<String, String> _environment;
  final Guard _guard;
  final List<void Function()> _cleanups = [];
  bool _initialized = false;
  bool _starting = false;
  bool _closed = false;

  static Duration Function() _running() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  // the parts, or null with the SDK off: every call starts here
  _Parts? _parts;
  // these still work after close, with the last answer that arrived
  Flags? _flags;

  /// Whether [init] has not finished yet: what is called in the meantime is lost.
  bool get isStarting => _starting;

  /// Whether the SDK is on.
  bool get isActive => _parts != null;

  /// The device's id, or `null` with the SDK off.
  String? get visitorId => _parts?.visit.visitorId;

  /// The visit's id, or `null` with the SDK off.
  String? get sessionId => _parts?.visit.sessionId;

  /// How many items are waiting in the queues.
  int get pending => _parts?.lanes.size ?? 0;

  // ----- turning on and off -----

  /// Turns the SDK on. `true` if it did, and then `Fita` installs the app's hooks.
  Future<bool> init(String? key, FitaOptions options) async {
    if (_initialized || _closed) {
      warnTwice();
      return false;
    }
    _initialized = true;
    _starting = Config.isEnabled(options, _environment);
    final on = await _guard.later('init', false, () => _start(key, options));
    _starting = false;
    return on;
  }

  /// The warning for the second `init`.
  void warnTwice() => _guard.warn('init:twice', 'Fita.init was called again; the first configuration stays.');

  Future<bool> _start(String? key, FitaOptions options) async {
    final config = await Config.read(key, options, _environment, _device, _guard);
    if (config == null || _closed) return false;
    final parts = _parts = _Parts(config, _device, _transport, _guard, _now, _clock);
    final flags = _flags = parts.flags;
    await parts.visit.load();
    parts.lanes.start();
    await flags.load();
    flags.start();
    parts.tracing.refresh();
    unawaited(parts.tracing.watchStarts());
    // close can come in the middle of init, and the native part has already been turned off
    if (_closed) return false;
    if (options.nativeCrashes || options.appHangs) {
      await _device.startNative({
        'key': config.key,
        'host': config.host,
        'env': config.env,
        'release': config.release,
        'service': config.service,
        'crashes': options.nativeCrashes,
        'hangs': options.appHangs,
      });
    }
    return true;
  }

  /// What to undo in `close` (the hooks that `Fita` installed in the app).
  void onClose(void Function() cleanup) => _cleanups.add(cleanup);

  /// Sends what is in the queue and waits for up to [timeout]. `true` if everything was sent.
  Future<bool> flush(Duration timeout) => _guard.later('flush', false, () async {
    _parts?.logs.sayDropped();
    return await _parts?.lanes.flush(timeout) ?? false;
  });

  /// `flush` for up to [timeout] and turns off. What was not sent stays on the device.
  Future<bool> close(Duration timeout) => _guard.later('close', false, () => _stop(timeout));

  Future<bool> _stop(Duration timeout) async {
    if (_closed) return true;
    final parts = _parts;
    if (parts == null) {
      _closed = true;
      return true;
    }
    final watch = Stopwatch()..start();
    parts.tracing.stop();
    parts.settings.stop();
    parts.logs.sayDropped();
    // before the queues: it still has its last chunk
    await parts.replays.close().timeout(timeout, onTimeout: () {});
    final done = await Future.wait([parts.lanes.flush(timeout), _device.closeNative(timeout)]);
    _closed = true;
    await parts.lanes.close();
    parts.flags.close();
    // the flags that have just arrived may still be on their way to disk, and the next launch starts from them
    final left = timeout - watch.elapsed;
    await parts.store.settled.timeout(left.isNegative ? Duration.zero : left, onTimeout: () {});
    for (final cleanup in _cleanups.reversed) {
      attempt(cleanup, null);
    }
    _cleanups.clear();
    _parts = null;
    _transport.close();
    return !done.contains(false);
  }

  // ----- what the device reports (the hooks) -----

  /// The first frame reached the screen: the cold start, with the time since the process started, if the device knows.
  void firstFrame() => _run('firstFrame', (parts) {
    final start = parts.config.device.processStart;
    final ms = start == null ? null : _now() - start;
    final known = ms != null && ms >= 0 && ms <= _longestStart.inMilliseconds;
    parts.analytics.appOpen(cold: true, startMs: known ? ms : null);
  });

  /// The app came back to the foreground, a warm start: the visit continues (or another one starts after 30 min)
  /// and the queue tries right away.
  void foreground() => _run('foreground', (parts) {
    if (parts.visit.resume()) parts.analytics.forgetScreen();
    unawaited(parts.visit.save());
    parts.lanes.wake();
    parts.tracing.refresh();
    parts.replays.changed();
    parts.analytics.appOpen(cold: false);
  });

  /// The app's first frame is on the screen, since [ago]; `null` when it already was when the SDK turned on.
  void drawn(Duration? ago) => _run('drawn', (parts) => parts.tracing.drawn(ago));

  /// Whether the time a screen takes is of use now.
  bool get measures => _guard.call('measures', false, () => _parts?.tracing.measures ?? false);

  /// The time of day, in ms since 1970.
  int get now => _now();

  /// A time that never goes back.
  Duration get clock => _clock();

  /// The screen [name] had its first drawing, [took] after the navigation, which was at [startMs].
  void screenDrawn(String name, int startMs, Duration took) =>
      _run('screenDrawn', (parts) => parts.tracing.screen(name, startMs, took));

  /// The app went to the background: what is in memory goes to the device and is sent right away, if possible.
  Future<void> background() => _guard.later('background', null, () async {
    final parts = _parts;
    if (parts == null) return;
    parts.visit.touch();
    parts.logs.sayDropped();
    // the logs and the errors do not wait for the recording's last chunk
    await Future.wait([
      parts.visit.save(),
      parts.lanes.persist(),
      parts.replays.background().then((_) => parts.lanes.persist()),
    ]);
    parts.lanes.wake();
  });

  /// The error nobody handled: it goes to the errors queue, which writes it to the device before sending.
  void uncaught(Object error, StackTrace? stack, String mechanism) =>
      _run('uncaught', (parts) => parts.capture.send(error, stack, handled: false, mechanism: mechanism));

  // ----- the public calls -----

  // Every call, only with the SDK on: before init and after close, it does nothing.
  void _run(String name, void Function(_Parts parts) body) {
    final parts = _parts;
    if (parts != null) _guard.call(name, null, () => body(parts));
  }

  /// A log at [level] (`debug`, `info`, `warn`, `error`). The [fields] can be an error, which goes as `error`.
  /// [origin] is the other logging system it came from, if it came from one (the `logging` package).
  void log(String level, Object? message, Object? fields, [String? origin]) =>
      _run(level, (parts) => parts.logs.write(level, message, fields, origin));

  /// A line the app printed.
  void printed(String line) => _run('print', (parts) => parts.logs.line(line, 'print'));

  /// Sends a handled error. Returns the event's id.
  String? captureError(Object? error, StackTrace? stack, Map<String, Object?>? fields) {
    final parts = _parts;
    if (parts == null) return null;
    return _guard.call(
      'captureError',
      null,
      () => parts.capture.send(error, stack ?? StackTrace.current, fields: fields, handled: true, mechanism: 'generic'),
    );
  }

  /// Says who the user is.
  void identify(Object? id, {String? email, String? company, Map<String, Object?>? properties}) =>
      _run('identify', (parts) {
        final known = personId(id);
        if (known == null) return;
        final before = parts.scope.person;
        final person = (id: known, email: email, company: company, properties: readProperties(properties));
        parts.scope.identify(person);
        parts.analytics.identify(person);
        // the same user with another plan may get other flags
        if (!sameFlags(before, person)) {
          unawaited(parts.flags.load(changed: true, saved: before?.id != known));
        }
      });

  /// An event of the app's own.
  void track(String event, Map<String, Object?>? properties) => _run('track', (parts) {
    if (event.isNotEmpty) parts.analytics.track(event, properties);
  });

  /// The screen that appeared. The same screen again, right after, does not count twice.
  void screen(String name) => _run('screen', (parts) {
    if (name.isEmpty) return;
    final path = Scope.path(name);
    parts.scope.show(path);
    parts.analytics.screen(path);
    parts.replays.screen();
  });

  /// On/off, right away.
  bool flag(String name, bool fallback) {
    final flags = _flags;
    return flags == null ? fallback : _guard.call('flag', fallback, () => flags.isOn(name, fallback));
  }

  /// The variant or the configuration value, right away.
  String variant(String name, String fallback) {
    final flags = _flags;
    return flags == null ? fallback : _guard.call('variant', fallback, () => flags.variant(name, fallback));
  }

  /// Waits for the user's flags for up to [timeout]. `true` if they arrived.
  Future<bool> ready(Duration timeout) =>
      _guard.later('ready', false, () async => await _flags?.ready(timeout) ?? false);

  /// `true` releases Analytics; `false` holds it again and deletes the id, the visit and the flags from the device.
  void consent(bool granted) => _run('consent', (parts) {
    if (!granted) {
      unawaited(parts.visit.withdraw());
      unawaited(parts.flags.forget());
      parts.tracing.withdraw();
      parts.replays.withdraw();
    } else if (!parts.visit.consented) {
      parts.visit.consented = true;
      unawaited(
        parts.visit.load().then((_) {
          _countScreen();
          _run('consent', (parts) => parts.replays.consented());
        }),
      );
      parts.tracing.refresh();
    }
  });

  // the screen the user is on counts: it appeared before the event could go out
  void _countScreen() => _run('consent', (parts) {
    final path = parts.scope.screen;
    if (path == null) return;
    parts.analytics.forgetScreen();
    parts.analytics.screen(path);
  });

  /// Whoever takes the pictures of the session recording. `null` when nobody would send them.
  ReplayLink? onReplay(ReplayListener listener) {
    final parts = _parts;
    return parts == null ? null : _guard.call('replay', null, () => parts.replays.listen(listener));
  }

  /// The `traceparent` for a request to the app's API, if the address is among the targets (and is not Fita).
  String? traceparent(Uri url) {
    final config = _parts?.config;
    if (config == null) return null;
    return _guard.call('traceparent', null, () => _isOurs(url, config) ? headerOf(newIds()) : null);
  }

  /// A request about to go out, for its header and to measure it.
  FitaRequest request(String method, Uri url) {
    final parts = _parts;
    final nothing = FitaRequest(null, null);
    if (parts == null) return nothing;
    return _guard.call('request', nothing, () {
      final config = parts.config;
      if (isTarget(url, [config.host])) return nothing;
      return parts.tracing.request(method, url, isTarget: _isOurs(url, config));
    });
  }

  static bool _isOurs(Uri url, Config config) =>
      !isTarget(url, [config.host]) && isTarget(url, config.options.tracePropagationTargets);
}

/// The parts of a client that is on. Each one receives only what it uses.
class _Parts {
  _Parts(this.config, Device device, Transport transport, Guard guard, int Function() now, Duration Function() clock) {
    final dir = config.device.dir;
    final root = dir == null ? null : Directory(dir);
    store = Store(root);
    scope = Scope(config, device);
    visit = Visit(store, now, consented: config.options.consent != FitaConsent.pending);
    final outbox = Outbox(config, guard);
    lanes = Lanes(config, root, transport, guard, now);
    logs = Logs(config, outbox, lanes.logs, scope, guard, now);
    capture = Capture(config, outbox, lanes.errors, scope, now);
    analytics = Analytics(config, outbox, lanes.events, scope, visit, now);
    flags = Flags(config, transport, guard, store, visit, scope, analytics, now);
    settings = Settings(config, store, transport, guard, now);
    tracing = Tracing(config, device, guard, settings, scope, visit, lanes, outbox, now: now, clock: clock);
    replays = Replays(config, guard, store, lanes, scope, visit, settings, now);
    capture.onSent = replays.failed;
  }

  final Config config;
  late final Store store;
  late final Scope scope;
  late final Visit visit;
  late final Lanes lanes;
  late final Logs logs;
  late final Capture capture;
  late final Analytics analytics;
  late final Flags flags;
  late final Settings settings;
  late final Tracing tracing;
  late final Replays replays;
}
