// The tests' fake device and fake network.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

  @override
  Future<DeviceInfo> info() async => DeviceInfo(
    dir: dir?.path,
    appId: 'com.shop.app',
    appVersion: version,
    appBuild: '42',
    processStart: processStart,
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
    sent.add(Sent(url, Map.of(headers), utf8.decode(body)));
    for (final r in results.entries) {
      if (url.endsWith(r.key)) return r.value;
    }
    return SendResult.sent;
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

  List<Map<String, Object?>> get errors => [for (final s in to('/api/1/envelope/')) s.envelopeEvent];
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

/// The best time of [body], in ms: it tries again until it is under [limit], up to 20 times. A busy machine stops a
/// test for longer than what is measured; what is really slow is slow in all of them.
int bestTime(int limit, void Function() body) {
  var best = 1 << 30;
  for (var i = 0; i < 20 && best >= limit; i++) {
    final watch = Stopwatch()..start();
    body();
    if (watch.elapsedMilliseconds < best) best = watch.elapsedMilliseconds;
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
