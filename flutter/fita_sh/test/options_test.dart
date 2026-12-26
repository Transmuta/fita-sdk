// The options and the calls as an app writes them: the limits, what is ignored, what is dropped, who is nobody, and
// the same error sent twice.

import 'dart:convert';
import 'dart:io';

import 'package:fita_sh/fita_sh.dart';
import 'package:fita_sh/src/client.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

const _wait = Duration(seconds: 5);
const _host = 'http://127.0.0.1:9';

/// An object that cannot be turned into text.
class Hostile {
  @override
  String toString() => throw StateError('no text');
}

class Plain {}

void main() {
  late Directory tmp;
  late FakeTransport net;
  late FakeDevice device;
  Client? open;
  var now = 0;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('fita-options-');
    net = FakeTransport();
    device = FakeDevice(tmp);
    now = DateTime.now().millisecondsSinceEpoch;
  });
  tearDown(() async {
    await open?.close(Duration.zero);
    await deleteFolder(tmp);
  });

  Future<Client> start(FitaOptions options, [Map<String, String> environment = const {}]) async {
    final c = open = Client(device: device, transport: net, now: () => now, environment: environment);
    expect(await c.init('fita_br_pub_test1234567890', options), isTrue);
    return c;
  }

  test('no request goes over what Fita takes with the public key', () async {
    final c = await start(const FitaOptions(host: _host, burst: FitaBurst.off));
    for (var i = 0; i < 250; i++) {
      c.log('info', 'log $i', {'text': 'x' * (i.isEven ? 10 : 2000)});
    }
    expect(await c.flush(_wait), isTrue);
    expect(net.items('/v1/logs'), hasLength(250));
    for (final request in net.to('/v1/logs')) {
      expect((request.json! as List).length, lessThanOrEqualTo(100));
      expect(utf8.encode(request.body).length, lessThanOrEqualTo(64 * 1024));
    }
  });

  test('the batch follows the app\'s own limits', () async {
    final c = await start(const FitaOptions(host: _host, batch: FitaBatch(maxItems: 2)));
    for (var i = 0; i < 5; i++) {
      c.log('info', '$i', null);
    }
    await c.flush(_wait);
    expect([for (final r in net.to('/v1/logs')) (r.json! as List).length], unorderedEquals([2, 2, 1]));
    expect(device.printed, isEmpty);
  });

  test('an option outside its range warns with what is used instead', () async {
    await start(
      const FitaOptions(
        host: _host,
        logLevel: 'loud',
        bufferBytes: 0,
        batch: FitaBatch(interval: Duration(minutes: 5), maxItems: 500, maxBytes: 1),
        burst: FitaBurst(max: -1),
      ),
    );
    expect(device.printedText, contains('the logLevel "loud" does not exist (debug, info, warn, error): using info'));
    expect(device.printedText, contains('bufferBytes must be more than 0: using 5 MB'));
    expect(device.printedText, contains('batch.interval goes from 0.1 s to 60 s: using 60.0 s'));
    expect(device.printedText, contains('batch.maxItems goes from 1 to 100: using 100'));
    expect(device.printedText, contains('batch.maxBytes goes from 1024 to 61440: using 1024'));
    expect(device.printedText, contains('burst takes a max of 0 or more'));
  });

  test('the burst cap drops, keeps the errors, and says how many it dropped', () async {
    final c = await start(const FitaOptions(host: _host, burst: FitaBurst(max: 3)));
    for (var i = 0; i < 10; i++) {
      c.log('info', 'loop', null);
    }
    c.log('error', 'the reason', null);
    await c.flush(_wait);
    final logs = net.items('/v1/logs');
    expect(
      [for (final l in logs) l['message']],
      ['loop', 'loop', 'loop', 'the reason', 'fita: 7 logs dropped by the burst cap'],
    );
    expect((logs.last['level'], logs.last['fita.dropped']), ('warn', 7));
    expect(device.printed.where((l) => l.contains('more than 3 logs')), hasLength(1));
    now += 5000;
    c.log('info', 'later', null);
    await c.flush(_wait);
    expect(net.items('/v1/logs').last['message'], 'later');
  });

  test('ignoreErrors: neither the error nor an id', () async {
    final c = await start(
      FitaOptions(host: _host, ignoreErrors: ['Bad state: x', 'StateError: no', RegExp('^timeout')]),
    );
    expect(c.captureError(StateError('no signal'), null, null), isNull);
    expect(c.captureError(Exception('timeout of 3 s'), null, null), isNull);
    c.uncaught(StateError('no signal'), null, 'zone');
    expect(c.captureError(StateError('another'), null, null), isNotNull);
    await c.flush(_wait);
    expect(net.errors, hasLength(1));
  });

  test('the same error goes once, and a constant one goes each time it happens', () async {
    final c = await start(const FitaOptions(host: _host));
    final error = StateError('x');
    final id = c.captureError(error, null, null);
    expect(c.captureError(error, null, null), id);
    c.uncaught(error, null, 'zone');
    const constant = FormatException('bad');
    final first = c.captureError(constant, null, null);
    c.uncaught(constant, null, 'zone');
    expect(c.captureError(constant, null, null), isNot(first));
    now += 11000;
    c.uncaught(constant, null, 'zone');
    c
      ..captureError('a text', null, null)
      ..captureError('a text', null, null);
    await c.flush(_wait);
    expect(net.errors, hasLength(6));
  });

  test('a null error is an error with a message', () async {
    final c = await start(const FitaOptions(host: _host));
    expect(c.captureError(null, null, null), isNotNull);
    await c.flush(_wait);
    final value = ((net.errors.single['exception']! as Map)['values']! as List).single as Map;
    expect((value['type'], value['value']), ('Error', 'No error was given (null)'));
  });

  test('the details go in the event, and a field of the app\'s with the same name wins', () async {
    final c = await start(const FitaOptions(host: _host));
    c.captureError(const OSError('refused', 111), null, {'order': 7});
    await c.flush(_wait);
    c.captureError(const SocketException('x', osError: OSError('refused', 111)), null, {'error.errno': 'mine'});
    await c.flush(_wait);
    expect(net.errors.first['extra'], {'error.errno': 111, 'order': 7});
    expect(net.errors.last['extra'], {'error.errno': 'mine'});
  });

  test('an error in place of the fields goes as the field error', () async {
    final c = await start(const FitaOptions(host: _host));
    c
      ..log('error', 'payment failed', StateError('no balance'))
      ..log('error', 'and again', {'error': const FormatException('bad'), 'order': 7});
    await c.flush(_wait);
    final [first, second] = net.items('/v1/logs');
    expect(first['error'], {'name': 'StateError', 'message': 'no balance'});
    expect(second['error'], {'name': 'FormatException', 'message': 'bad'});
    expect(second['order'], 7);
  });

  test('nobody signed in is not a user', () async {
    final c = await start(const FitaOptions(host: _host, keepProperties: ['plan']));
    for (final id in <Object?>[
      null,
      '',
      '  ',
      'null',
      'undefined',
      double.nan,
      Plain(),
      Hostile(),
      {'id': 7},
      [7],
      (7, 8),
      main,
    ]) {
      c.identify(id);
    }
    c.log('info', 'nobody', null);
    c.identify(42, email: 'ana@shop.example', properties: {'plan': 'pro', 'note': 'free text', 'bad': Hostile()});
    c.log('info', 'someone', null);
    await c.flush(_wait);
    final [nobody, someone] = net.items('/v1/logs');
    expect(nobody.containsKey('user_id'), isFalse);
    expect(someone['user_id'], '42');
    final identifies = [
      for (final e in net.items('/v1/events'))
        if (e['type'] == 'identify') e,
    ];
    expect(identifies, hasLength(1));
    expect(identifies.single['traits'], {
      'email': 'ana@shop.example',
      'properties': {'plan': 'pro'},
    });
  });

  test('a target is a host, the start of an address up to the end of a piece, or an expression', () async {
    final c = await start(
      FitaOptions(
        host: _host,
        tracePropagationTargets: ['https://api.shop.example/v1', 'pay.example:8443', RegExp(r'\.internal/')],
      ),
    );
    bool goes(String url) => c.traceparent(Uri.parse(url)) != null;
    expect(goes('https://api.shop.example/v1'), isTrue);
    expect(goes('https://API.shop.example/v1/orders'), isTrue);
    expect(goes('https://api.shop.example/v1?x=1'), isTrue);
    expect(goes('https://api.shop.example/v10'), isFalse);
    expect(goes('https://api.shop.example/v2'), isFalse);
    expect(goes('https://pay.example:8443/x'), isTrue);
    expect(goes('https://pay.example/x'), isFalse);
    expect(goes('https://orders.internal/x'), isTrue);
    expect(goes('$_host/v1/logs'), isFalse);
    expect(goes('/relative'), isFalse);
  });

  test('a target that is only the origin does not match another site that starts the same', () async {
    final c = await start(const FitaOptions(host: _host, tracePropagationTargets: ['https://api.shop.example', '*']));
    expect(c.traceparent(Uri.parse('https://anything.example/')), isNotNull);
    await c.close(Duration.zero);
    final only = await start(const FitaOptions(host: _host, tracePropagationTargets: ['https://api.shop.example']));
    expect(only.traceparent(Uri.parse('https://api.shop.example.other.site/')), isNull);
    expect(only.traceparent(Uri.parse('https://api.shop.example/')), isNotNull);
  });

  test('without a release, it warns, and not in development', () async {
    device.version = null;
    final c = await start(const FitaOptions(host: _host));
    expect(device.printedText, contains('no release:'));
    await c.close(Duration.zero);
    device.printed.clear();
    await start(const FitaOptions(host: _host, env: 'development'));
    expect(device.printedText, isNot(contains('no release:')));
  });

  test('close respects its deadline', () async {
    final c = await start(const FitaOptions(host: _host));
    net.offline = true;
    c.log('info', 'x', null);
    final watch = Stopwatch()..start();
    expect(await c.close(const Duration(milliseconds: 300)), isFalse);
    expect(watch.elapsedMilliseconds, lessThan(1500));
  });
}
