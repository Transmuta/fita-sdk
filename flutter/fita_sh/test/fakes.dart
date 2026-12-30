// The tests' fake device and fake network.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:fita_sh/src/device.dart';
import 'package:fita_sh/src/transport.dart';

/// A device: the folder is a temporary folder, and the console, a list.
class FakeDevice implements Device {
  FakeDevice(this.dir);

  final Directory? dir;
  final printed = <String>[];
  final native = <String, Object?>{};
  final scopes = <Map<String, Object?>>[];
  bool nativeClosed = false;
  String? version = '2.14.1';
  int? processStart = DateTime.now().millisecondsSinceEpoch - 800;
  String? os = 'Android';

  /// What the native part measured; [startsAsked] is how many times Dart waited for it.
  Completer<AppStart?>? waitingStart;
  int startsAsked = 0;
  final drawnAgo = <Duration?>[];
  bool? online = true;

  @override
  Future<AppStart?> nextStart() {
    startsAsked++;
    return (waitingStart = Completer()).future;
  }

  /// The app started: Dart is told, if it is waiting.
  void started({required int ms, bool cold = true, int at = 1798459200000}) {
    final waiting = waitingStart;
    waitingStart = null;
    waiting?.complete((cold: cold, at: at, took: Duration(milliseconds: ms)));
  }

  @override
  void drawn(Duration? ago) => drawnAgo.add(ago);

  @override
  Future<bool?> isOnline() async => online;

  @override
  Future<DeviceInfo> info() async => DeviceInfo(
    dir: dir?.path,
    appId: 'com.shop.app',
    appVersion: version,
    appBuild: '42',
    processStart: processStart,
    os: os,
    contexts: const {
      'os': {'name': 'Android', 'version': '16'},
    },
  );

  @override
  Future<void> startNative(Map<String, Object?> config) async => native.addAll(config);

  @override
  void scope(String? userId, Map<String, String> flags, String? screen) =>
      scopes.add({'userId': userId, 'flags': flags, 'screen': screen});

  @override
  Future<bool> closeNative(Duration timeout) async {
    nativeClosed = true;
    return true;
  }

  @override
  void print(String line) => printed.add(line);

  String get printedText => printed.join('\n');
}

/// A request that reached the fake network.
class Sent {
  Sent(this.url, this.headers, this.body);

  final String url;
  final Map<String, String> headers;
  final String body;

  Object? get json => jsonDecode(body);

  /// The event inside a Sentry envelope (the third line).
  Map<String, Object?> get envelopeEvent => jsonDecode(body.split('\n')[2]) as Map<String, Object?>;
}

/// The fake network: keeps what goes out and answers what the test tells it to.
class FakeTransport extends Transport {
  final sent = <Sent>[];
  final flagRequests = <Map<String, Object?>>[];
  final results = <String, SendResult>{};
  bool offline = false;
  int flagsStatus = 200;
  bool flagsTooBig = false;
  Duration flagsDelay = Duration.zero;
  String flagsBody = '{"flags":{"new-checkout":{"variant":"on","value":"true"},"price":{"variant":"b","value":""}}}';

  @override
  Future<SendResult> send(String url, Map<String, String> headers, List<int> body) async {
    await Future<void>.delayed(Duration.zero);
    if (offline) return SendResult.again;
    sent.add(Sent(url, Map.of(headers), utf8.decode(isGzip(body) ? gzip.decode(body) : body)));
    for (final r in results.entries) {
      if (url.endsWith(r.key)) return r.value;
    }
    return SendResult.sent;
  }

  /// How long Fita takes to say it.
  Duration settingsDelay = Duration.zero;

  /// What Fita answers to how much of the device's traces to send (`GET /v1/app`), and the addresses it was asked in.
  final settingsAsked = <String>[];
  int settingsStatus = 200;
  String? settingsBody = '{"traces":{"sample_rate":0}}';

  @override
  Future<Response> get(String url, Map<String, String> headers, int limit) async {
    if (offline) throw const SocketException('no network');
    settingsAsked.add(url);
    if (settingsDelay > Duration.zero) await Future<void>.delayed(settingsDelay);
    final body = settingsBody;
    return Response(settingsStatus, body == null ? null : utf8.encode(body));
  }

  @override
  Future<Response> call(String url, Map<String, String> headers, List<int> body, int limit) async {
    if (offline) throw const SocketException('no network');
    flagRequests.add(jsonDecode(utf8.decode(body)) as Map<String, Object?>);
    if (flagsDelay > Duration.zero) await Future<void>.delayed(flagsDelay);
    return Response(flagsStatus, flagsTooBig ? null : utf8.encode(flagsBody));
  }

  List<Sent> to(String path) => [
    for (final s in sent)
      if (s.url.endsWith(path)) s,
  ];

  /// The items of every request to a list route (`/v1/logs`, `/v1/events`).
  List<Map<String, Object?>> items(String path) => [
    for (final s in to(path))
      for (final i in s.json! as List<Object?>) i! as Map<String, Object?>,
  ];

  /// The spans of every request with the device's traces.
  List<Map<String, Object?>> get spans => [
    for (final s in to('/v1/traces'))
      for (final span in spansOf(s.json)) span,
  ];

  List<Map<String, Object?>> get errors => [for (final s in to('/api/1/envelope/')) s.envelopeEvent];
}

/// The spans of a request in OTLP.
List<Map<String, Object?>> spansOf(Object? body) => [
  for (final resource in (body! as Map)['resourceSpans'] as List<Object?>)
    for (final scope in (resource! as Map)['scopeSpans'] as List<Object?>)
      ...((scope! as Map)['spans'] as List<Object?>).cast<Map<String, Object?>>(),
];

/// The value of an attribute of a span, or `null`.
Object? attributeOf(Map<String, Object?> span, String name) {
  for (final pair in (span['attributes']! as List<Object?>).cast<Map<String, Object?>>()) {
    if (pair['key'] == name) return (pair['value']! as Map).values.single;
  }
  return null;
}

/// Waits for [condition] to become true, for up to [seconds].
Future<bool> eventually(bool Function() condition, [double seconds = 5]) async {
  final deadline = DateTime.now().add(Duration(milliseconds: (seconds * 1000).round()));
  while (DateTime.now().isBefore(deadline)) {
    if (condition()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return condition();
}

/// Compares two JSON values, ignoring the order of the keys.
bool deepEquals(Object? a, Object? b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final k in a.keys) {
      if (!b.containsKey(k) || !deepEquals(a[k], b[k])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!deepEquals(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is num && b is num) return a == b;
  return a == b;
}

/// A text in repeated pieces, `[text, times]`, with a [part] of its repetitions.
String build(List<Object?> pieces, [int part = 1]) => [
  for (final piece in pieces.cast<List<Object?>>()) (piece[0]! as String) * max(1, (piece[1]! as int) ~/ part),
].join();

/// How many times longer [run] takes with the whole text than with a part of it (`cost_growth_about`, in
/// `contract/driver_text.json`): a slow machine passes, and a quadratic rule does not. It measures again until it is
/// within the [limits].
double growthOf(void Function(String text) run, List<Object?> pieces, Map<String, Object?> limits) {
  final whole = build(pieces);
  final few = build(pieces, limits['part']! as int);
  final tries = limits['tries']! as int;
  var ratio = double.infinity;
  for (var i = 0; i < tries && ratio > (limits['max_ratio']! as num); i++) {
    final short = _timeOf(() => run(few), tries);
    final long = _timeOf(() => run(whole), tries);
    if (long > (limits['max_ms']! as int) * 1000) throw StateError('it hangs: $long us');
    ratio = min(ratio, long / short);
  }
  return ratio;
}

/// The time of one run, in microseconds: the best of [tries], each with enough runs for the clock to see.
double _timeOf(void Function() run, int tries) {
  var best = double.infinity;
  for (var i = 0; i < tries; i++) {
    final watch = Stopwatch()..start();
    var runs = 0;
    while (watch.elapsedMicroseconds < 1000) {
      run();
      runs++;
    }
    best = min(best, watch.elapsedMicroseconds / runs);
  }
  return best;
}

/// Deletes a test's folder. The SDK may still be finishing a write when the test ends (a close with no wait does
/// not wait for the disk): it tries again for up to 2 s.
Future<void> deleteFolder(Directory dir) async {
  for (var i = 0; ; i++) {
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      return;
    } on FileSystemException {
      if (i >= 40) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}
