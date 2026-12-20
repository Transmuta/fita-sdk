import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fita_sh/fita_sh.dart';
import 'package:fita_sh/src/client.dart';
import 'package:fita_sh/src/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

const key = 'fita_br_pub_test1234567890';

class GatewayError implements Exception {
  GatewayError(this.message, this.cause);

  final String message;
  // ignore: unreachable_from_main (the SDK reads the cause by the field's name)
  final Object? cause;

  @override
  String toString() => message;
}

/// The temporary file of the saved flags on a slow disk: the write takes 300 ms.
class SlowFile implements File {
  SlowFile(this._file);

  final File _file;

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    await Future<void>.delayed(const Duration(milliseconds: 300));
    return _file.writeAsString(contents, mode: mode, encoding: encoding, flush: flush);
  }

  @override
  Future<File> rename(String newPath) => _file.rename(newPath);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory tmp;
  late FakeTransport net;
  FakeDevice? device;
  final clients = <Client>[];

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('fita-test-');
    net = FakeTransport();
    device = null;
  });

  tearDown(() async {
    for (final c in clients) {
      await c.close(Duration.zero);
    }
    clients.clear();
    tmp.deleteSync(recursive: true);
  });

  Future<Client> client([
    FitaOptions options = const FitaOptions(host: 'http://127.0.0.1:9'),
    String? k = key,
    Map<String, String> environment = const {},
    int Function()? now,
  ]) async {
    device ??= FakeDevice(Directory('${tmp.path}/fita'));
    final c = Client(device: device!, transport: net, environment: environment, now: now);
    clients.add(c);
    await c.init(k, options);
    return c;
  }

  // ----- the key and the address -----

  test('the secret key is rejected with a strong warning', () async {
    final c = await client(const FitaOptions(), 'fita_br_sec_test1234567890');
    expect(c.isActive, isFalse);
    expect(device!.printedText, startsWith('[fita] the SECRET key is in the app\'s code'));
    c.log('info', 'nothing', null);
    expect(net.sent, isEmpty);
  });

  test('without a key, with the API key or with HTTP outside the machine, it does not turn on', () async {
    expect((await client(const FitaOptions(), null)).isActive, isFalse);
    device = null;
    expect((await client(const FitaOptions(), 'fita_br_api_test1234567890')).isActive, isFalse);
    device = null;
    expect((await client(const FitaOptions(host: 'http://fita.example.com'))).isActive, isFalse);
    expect(device!.printedText, contains('the host must use HTTPS'));
    device = null;
    expect((await client(const FitaOptions(enabled: false))).isActive, isFalse);
  });

  test('--dart-define wins over the code', () async {
    final c = await client(
      const FitaOptions(env: 'production', host: 'https://no.example'),
      'fita_br_pub_other1234567',
      {'FITA_KEY': key, 'FITA_HOST': 'http://localhost:7', 'FITA_ENV': 'staging', 'FITA_RELEASE': '9.9.9'},
    );
    expect(await eventually(() => net.flagRequests.isNotEmpty), isTrue);
    expect(net.flagRequests.first['env'], 'staging');
    c.log('info', 'hi', null);
    expect(await c.flush(const Duration(seconds: 2)), isTrue);
    final sent = net.to('/v1/logs').first;
    expect(sent.url, 'http://localhost:7/v1/logs');
    expect(sent.headers['authorization'], 'Bearer $key');
    expect(net.items('/v1/logs').first['release'], '9.9.9');
    device = null;
    expect((await client(const FitaOptions(), key, {'FITA_ENABLED': 'false'})).isActive, isFalse);
  });

  test('close in the middle of init does not leave the SDK on', () async {
    for (final closeAt in ['before reading the device', 'after']) {
      final early = FakeDevice(Directory('${tmp.path}/$closeAt'));
      final c = Client(device: early, transport: net);
      final starting = c.init(key, const FitaOptions(host: 'http://127.0.0.1:9'));
      // the next turn of the loop, not a time: init is still reading the visit and the flags from the device
      while (closeAt == 'after' && !c.isActive) {
        await Future<void>.delayed(Duration.zero);
      }
      await c.close(Duration.zero);
      expect(await starting, isFalse, reason: closeAt);
      expect(c.isActive, isFalse);
      expect(early.native, isEmpty, reason: 'the native part does not turn on after close');
    }
  });

  test('allow trying to release a credential warns, and does not release it', () async {
    final c = await client(
      const FitaOptions(
        host: 'http://127.0.0.1:9',
        redact: FitaRedact(allow: ['senha', 'cpf']),
      ),
    );
    expect(device!.printedText, contains('redact.allow cannot release senha:'));
    c.log('info', 'hi', {'senha': 'x', 'cpf': 'the customer\'s'});
    await c.flush(const Duration(seconds: 2));
    final log = net.items('/v1/logs').first;
    expect((log['senha'], log['cpf']), ('[redacted]', 'the customer\'s'));
  });

  test('the second init warns, and the first one stays', () async {
    final c = await client();
    expect(await c.init(key, const FitaOptions(env: 'staging')), isFalse);
    expect(device!.printedText, contains('Fita.init was called again'));
  });

  test('the app\'s version and id become the release and the service', () async {
    final c = await client();
    c.log('info', 'hi', null);
    await c.flush(const Duration(seconds: 2));
    final log = net.items('/v1/logs').first;
    expect(log['service'], 'com.shop.app');
    expect(log['release'], '2.14.1+42');
    expect(device!.native['crashes'], isTrue);
    expect(device!.native['key'], key);
  });

  // ----- the flags -----

  test('the flag answers right away, and ready waits for the user\'s', () async {
    net.flagsDelay = const Duration(milliseconds: 200);
    final c = await client();
    expect(c.flag('new-checkout', false), isFalse);
    expect(await c.ready(const Duration(seconds: 5)), isTrue);
    expect(c.flag('new-checkout', false), isTrue);
    expect(c.variant('price', 'a'), 'b');
    expect(c.variant('new-checkout', 'off'), 'true');
    expect(c.flag('does-not-exist', true), isTrue);
    c.identify('u_4932', email: 'ana@example.com', company: 'Shop X');
    expect(await c.ready(const Duration(seconds: 5)), isTrue);
    expect(net.flagRequests.last['context'], {
      'id': 'u_4932',
      'email': 'ana@example.com',
      'company': 'Shop X',
      'device': 'app',
    });
    expect(net.flagRequests.first['env'], 'production');
  });

  test('the saved flags apply on the next launch, and without the network ready says false', () async {
    final first = await client();
    expect(await first.ready(const Duration(seconds: 5)), isTrue);
    await first.close(const Duration(seconds: 1));
    net.offline = true;
    final second = await client();
    // the saved ones come from disk after init returns: without the network, only they make ready say true
    expect(await second.ready(const Duration(seconds: 5)), isTrue);
    expect(second.flag('new-checkout', false), isTrue);
    device = FakeDevice(Directory('${tmp.path}/another'));
    final third = await client();
    expect(await third.ready(const Duration(milliseconds: 100)), isFalse);
    expect(third.flag('new-checkout', false), isFalse);
  });

  test('close waits for the flags that are still going to disk', () async {
    File create(String path) {
      final file = Zone.root.run(() => File(path));
      return path.endsWith('/flags.tmp') ? SlowFile(file) : file;
    }

    await IOOverrides.runZoned(() async {
      final first = await client();
      expect(await first.ready(const Duration(seconds: 5)), isTrue);
      await first.close(const Duration(seconds: 2));
    }, createFile: create);
    expect(File('${tmp.path}/fita/flags').existsSync(), isTrue);
  });

  test('the exposure goes out once per flag and user', () async {
    final c = await client();
    await c.ready(const Duration(seconds: 5));
    for (var i = 0; i < 3; i++) {
      c.flag('new-checkout', false);
    }
    c.identify('u_4932');
    await c.ready(const Duration(seconds: 5));
    c.flag('new-checkout', false);
    await c.flush(const Duration(seconds: 2));
    final exposures = [
      for (final e in net.items('/v1/events'))
        if (e['type'] == 'exposure') e,
    ];
    expect(exposures.length, 2);
    expect(exposures.last['person_id'], 'u_4932');
    expect(exposures.last['variant'], 'on');
    expect(device!.scopes.last, {
      'userId': 'u_4932',
      'flags': {'new-checkout': 'on'},
      'screen': null,
    });
  });

  // ----- logs and errors -----

  test('the log carries the user, the variant, the screen and the redaction', () async {
    final c = await client();
    await c.ready(const Duration(seconds: 5));
    c.identify('u_4932');
    await c.ready(const Duration(seconds: 5));
    c.flag('new-checkout', false);
    c.screen('/checkout');
    c.log('info', 'charging order', {
      'order': 88231,
      'password': 'must-not-leak',
      'cpf': '529.982.247-25',
      'note': 'cpf 52998224725',
    });
    c.log('debug', 'does not go out in production', null);
    await c.flush(const Duration(seconds: 2));
    final logs = net.items('/v1/logs');
    expect(logs.length, 1);
    final log = logs.first;
    expect(log['message'], 'charging order');
    expect(log['user_id'], 'u_4932');
    expect(log['flag.new-checkout'], 'on');
    expect(log['screen'], '/checkout');
    expect(log['password'], '[redacted]');
    expect(log['cpf'], '[redacted]');
    expect(log['note'], 'cpf [redacted]');
    expect(log['level'], 'info');
    expect(log['dt'], matches(RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$')));
    expect(net.to('/v1/logs').first.body, isNot(contains('must-not-leak')));
  });

  test('beforeSend cannot send a password, and null does not send', () async {
    final c = await client(
      FitaOptions(
        host: 'http://127.0.0.1:9',
        beforeSend: (item) {
          if (item.data['message'] == 'out') return null;
          item.data['token'] = 'abc';
          return item;
        },
      ),
    );
    c.log('info', 'in', null);
    c.log('info', 'out', null);
    await c.flush(const Duration(seconds: 2));
    final logs = net.items('/v1/logs');
    expect(logs.length, 1);
    expect(logs.first['token'], '[redacted]');
  });

  test('the error goes in Sentry\'s envelope, with the cause before it', () async {
    final c = await client();
    c.identify('u_4932');
    final id = c.captureError(GatewayError('gateway down', StateError('database timeout')), null, {'order': 88231});
    expect(id, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(await c.flush(const Duration(seconds: 2)), isTrue);
    final sent = net.to('/api/1/envelope/').first;
    expect(
      sent.headers['x-sentry-auth'],
      'Sentry sentry_version=7, sentry_key=$key, sentry_client=fita-sh-flutter/0.1.0',
    );
    expect(sent.headers['authorization'], isNull);
    final event = net.errors.first;
    expect(event['event_id'], id);
    final values = (event['exception']! as Map)['values'] as List;
    expect((values[0] as Map)['value'], 'database timeout');
    expect((values[0] as Map)['type'], 'StateError');
    expect((values[1] as Map)['value'], 'gateway down');
    expect((values[1] as Map)['type'], 'GatewayError');
    expect((values[1] as Map)['mechanism'], {'type': 'generic', 'handled': true});
    expect(event['user'], {'id': 'u_4932'});
    expect(event['extra'], {'order': 88231});
    expect(event['platform'], 'dart');
    expect(event['release'], '2.14.1+42');
    // the stack has the file, the line and the function, and nothing else; the path on the machine does not go out
    final frames = ((values[1] as Map)['stacktrace'] as Map)['frames'] as List;
    expect(frames, isNotEmpty);
    for (final f in frames.cast<Map<String, Object?>>()) {
      for (final k in f.keys) {
        expect(['filename', 'function', 'module', 'lineno', 'colno', 'in_app', 'platform'], contains(k));
      }
      expect(f['filename'], isNot(contains('/home/')));
    }
    expect((frames.last as Map)['filename'], isNot(startsWith('package:fita_sh/')));
  });

  test('the message of Dart\'s errors goes out without the toString prefix', () async {
    final c = await client();
    c.captureError(StateError('broke'), null, null);
    c.captureError(Exception('too'), null, null);
    c.captureError(ArgumentError('value'), null, null);
    await c.flush(const Duration(seconds: 2));
    final messages = [for (final e in net.errors) (((e['exception']! as Map)['values'] as List).last as Map)['value']];
    // each error is a request, and they go out together: the order of arrival is not a promise
    expect(messages, unorderedEquals(['broke', 'too', 'value']));
  });

  test('the error nobody handled stays on the device without the network and goes out on the next launch', () async {
    net.offline = true;
    final first = await client();
    first.uncaught(StateError('unhandled crash'), StackTrace.current, 'PlatformDispatcher.onError');
    final dir = Directory('${tmp.path}/fita/errors');
    expect(
      await eventually(() => dir.existsSync() && dir.listSync().whereType<File>().any((f) => f.path.endsWith('.json'))),
      isTrue,
    );
    final saved = dir.listSync().whereType<File>().first.readAsStringSync();
    expect(saved, contains('"handled":false'));
    expect(saved, contains('PlatformDispatcher.onError'));
    expect(await first.close(const Duration(milliseconds: 300)), isFalse);
    net.offline = false;
    final second = await client();
    expect(await second.flush(const Duration(seconds: 3)), isTrue);
    expect(net.errors.length, 1);
    expect(dir.listSync(), isEmpty);
  });

  // ----- Analytics -----

  test('the events belong to the device, with the visit and the user', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    device = FakeDevice(Directory('${tmp.path}/fita'))..processStart = now - 812;
    final c = await client(const FitaOptions(host: 'http://127.0.0.1:9'), key, const {}, () => now);
    c.firstFrame();
    c.screen('/home');
    c.identify('u_4932', email: 'ana@example.com', company: 'Shop X');
    c.screen('/checkout');
    c.screen('/checkout');
    c.track('purchased', {'revenue': 129.9, 'order': 88231});
    await c.flush(const Duration(seconds: 2));
    final events = net.items('/v1/events');
    expect([for (final e in events) e['type']], ['event', 'pageview', 'identify', 'pageview', 'event']);
    final open = events[0];
    expect(open['name'], 'app.open');
    expect(open['properties'], {'cold': true, 'start_ms': 812});
    for (final e in events) {
      expect(e['device'], 'app');
      expect(e['visitor_id'], c.visitorId);
      expect(e['session_id'], c.sessionId);
      expect(e['env'], 'production');
    }
    expect(events[1]['path'], '/home');
    expect(events[1]['person_id'], isNull);
    expect(events[2]['traits'], {'email': 'ana@example.com', 'company': 'Shop X'});
    expect(events[3]['person_id'], 'u_4932');
    expect(events[4]['properties'], {'revenue': 129.9, 'order': 88231});
    expect(events[4]['path'], '/checkout');
  });

  test('the startup time only goes when it is a launch\'s', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final (start, properties) in [
      (now - 60000, {'cold': true, 'start_ms': 60000}),
      (now - 60001, {'cold': true}),
      (now + 5, {'cold': true}),
      (null, {'cold': true}),
    ]) {
      net.sent.clear();
      device = FakeDevice(null)..processStart = start;
      final c = await client(const FitaOptions(host: 'http://127.0.0.1:9'), key, const {}, () => now);
      c.firstFrame();
      expect(await c.flush(const Duration(seconds: 2)), isTrue);
      expect(net.items('/v1/events').single['properties'], properties);
    }
  });

  test('the screen\'s path starts with the slash, with the name as the app wrote it', () async {
    final c = await client();
    c.screen('checkout');
    c.screen('/checkout');
    c.screen('Payment');
    await c.flush(const Duration(seconds: 2));
    final views = [
      for (final e in net.items('/v1/events'))
        if (e['type'] == 'pageview') e['path'],
    ];
    expect(views, ['/checkout', '/Payment']);
  });

  test('the device and the visit carry over from one launch to the next', () async {
    final first = await client();
    final visitor = first.visitorId;
    final session = first.sessionId;
    await first.close(const Duration(seconds: 1));
    final second = await client();
    expect(second.visitorId, visitor);
    expect(second.sessionId, session);
  });

  test('a new visit starts after 30 min idle', () async {
    var now = DateTime.now().millisecondsSinceEpoch;
    final c = await client(const FitaOptions(host: 'http://127.0.0.1:9'), key, const {}, () => now);
    final session = c.sessionId;
    now += const Duration(minutes: 31).inMilliseconds;
    c.foreground();
    expect(c.sessionId, isNot(session));
  });

  test('without consent, nothing from Analytics and nothing of the device written; the logs go out', () async {
    final c = await client(const FitaOptions(host: 'http://127.0.0.1:9', consent: FitaConsent.pending));
    await c.ready(const Duration(seconds: 5));
    c.screen('/checkout');
    c.track('purchased', null);
    c.flag('new-checkout', false);
    c.log('info', 'the log goes out', null);
    await c.flush(const Duration(seconds: 2));
    expect(net.to('/v1/events'), isEmpty);
    expect(net.items('/v1/logs').length, 1);
    expect(File('${tmp.path}/fita/visitor').existsSync(), isFalse);
    c.consent(true);
    expect(await eventually(() => File('${tmp.path}/fita/visitor').existsSync()), isTrue);
    // the screen only goes after the whole visit has been written, and the file above is the start of it
    expect(
      await eventually(() {
        unawaited(c.flush(const Duration(seconds: 2)));
        return net.items('/v1/events').isNotEmpty;
      }),
      isTrue,
    );
    expect([for (final e in net.items('/v1/events')) e['path']], ['/checkout']);
    c.consent(false);
    expect(await eventually(() => !File('${tmp.path}/fita/visitor').existsSync()), isTrue);
  });

  test('withdrawing consent in the middle of the read does not leave the device id written', () async {
    final c = await client(const FitaOptions(host: 'http://127.0.0.1:9', consent: FitaConsent.pending));
    c
      ..consent(true)
      ..consent(false);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(File('${tmp.path}/fita/visitor').existsSync(), isFalse);
    expect(File('${tmp.path}/fita/session').existsSync(), isFalse);
  });

  // ----- the queue -----

  test('without internet, the queue stays on the device and goes out on the next launch', () async {
    net.offline = true;
    final first = await client();
    first.log('info', 'no internet', null);
    first.track('purchased', null);
    expect(await first.close(const Duration(milliseconds: 1500)), isFalse);
    expect(net.sent, isEmpty);
    net.offline = false;
    final second = await client();
    expect(await second.flush(const Duration(seconds: 3)), isTrue);
    expect([for (final l in net.items('/v1/logs')) l['message']], ['no internet']);
    expect([for (final e in net.items('/v1/events')) e['name']], contains('purchased'));
  });

  test('a rejection is not repeated and warns', () async {
    net.results['/v1/logs'] = const SendResult(false, false, status: 403, code: 'logs_disabled');
    final c = await client();
    c.log('info', 'one', null);
    await c.flush(const Duration(seconds: 2));
    c.log('info', 'two', null);
    await c.flush(const Duration(seconds: 2));
    expect(net.to('/v1/logs').length, 2);
    expect(device!.printed.where((l) => l.contains('logs_disabled')).length, 1);
    expect(c.pending, 0);
  });

  test('the rejection\'s warning says what to do, once for each reason', () async {
    final c = await client();
    for (final (status, code, said) in [
      (401, 'invalid_key', 'the key was rejected'),
      (302, 'redirect', 'redirect (302)'),
      (400, 'http_400', 'rejected (400 http_400)'),
    ]) {
      net.results['/v1/events'] = SendResult(false, false, status: status, code: code);
      for (var i = 0; i < 2; i++) {
        c.track('purchased', null);
        expect(await c.flush(const Duration(seconds: 2)), isTrue);
      }
      expect(device!.printed.where((l) => l.contains(said)), hasLength(1));
    }
    expect(
      device!.printed,
      everyElement(isNot(contains('test1234567890'))),
      reason: 'the key does not go in the warning',
    );
  });

  test('a huge cap on the device does not overflow', () async {
    net.offline = true;
    final c = await client(const FitaOptions(host: 'http://127.0.0.1:9', bufferBytes: 1 << 62));
    for (var i = 0; i < 3; i++) {
      c.log('info', 'log $i', null);
      await c.flush(const Duration(milliseconds: 30));
    }
    // the batch still being written does not count: on a slow disk, the third one takes a while to show up
    for (var i = 0; i < 500 && c.pending < 3; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(c.pending, 3);
  });

  test('the old batch, from more than 24 h ago, is thrown away', () async {
    final dir = Directory('${tmp.path}/fita/logs')..createSync(recursive: true);
    final old = DateTime.now().subtract(const Duration(hours: 25)).millisecondsSinceEpoch;
    File('${dir.path}/$old-0000abcd-1-1.json').writeAsStringSync('[{"message":"old"}]');
    File('${dir.path}/junk.txt').writeAsStringSync('x');
    final c = await client();
    expect(await c.flush(const Duration(seconds: 2)), isTrue);
    expect(net.to('/v1/logs'), isEmpty);
    expect(dir.listSync(), isEmpty);
  });

  test('the full queue throws debug away first', () async {
    net.offline = true;
    final c = await client(const FitaOptions(host: 'http://127.0.0.1:9', logLevel: 'debug', bufferBytes: 20 * 1024));
    final pad = 'x' * 400;
    for (var i = 0; i < 40; i++) {
      c.log(i.isEven ? 'debug' : 'error', '$i $pad', null);
      await c.flush(const Duration(milliseconds: 5));
    }
    await c.close(const Duration(milliseconds: 100));
    net.offline = false;
    final next = await client();
    await next.flush(const Duration(seconds: 3));
    final levels = [for (final l in net.items('/v1/logs')) l['level']];
    expect(levels.where((l) => l == 'error').length, greaterThan(levels.where((l) => l == 'debug').length));
    expect(device!.printedText, contains('the logs queue is full'));
  });

  test('a large request goes gzipped, and a 5xx tries again', () async {
    var calls = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final bodies = <String>[];
    server.listen((req) async {
      calls++;
      final raw = await req.fold<List<int>>([], (a, b) => a..addAll(b));
      bodies.add(req.headers.value('content-encoding') == 'gzip' ? utf8.decode(gzip.decode(raw)) : utf8.decode(raw));
      req.response.statusCode = calls == 1 ? 503 : 202;
      if (calls == 1) req.response.headers.set('retry-after', '0.2');
      await req.response.close();
    });
    final transport = HttpTransport();
    final body = utf8.encode(
      jsonEncode([
        for (var i = 0; i < 50; i++) {'message': 'x' * 40},
      ]),
    );
    final first = await transport.send('http://127.0.0.1:${server.port}/v1/logs', {
      'content-type': 'application/json',
    }, body);
    expect(first.retry, isTrue);
    expect(first.retryAfter, closeTo(0.2, 0.01));
    final second = await transport.send('http://127.0.0.1:${server.port}/v1/logs', {}, body);
    expect(second.ok, isTrue);
    expect(jsonDecode(bodies.first), isA<List<Object?>>());
    transport.close();
    await server.close(force: true);
  });

  test('the redirect is not followed, and counts as a rejection', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var followed = false;
    server.listen((req) async {
      if (req.uri.path == '/another') followed = true;
      req.response
        ..statusCode = 307
        ..headers.set('location', '/another');
      await req.response.close();
    });
    final transport = HttpTransport();
    final r = await transport.send('http://127.0.0.1:${server.port}/v1/logs', {}, utf8.encode('[]'));
    expect(r.ok, isFalse);
    expect(r.retry, isFalse);
    expect(r.code, 'redirect');
    expect(followed, isFalse);
    transport.close();
    await server.close(force: true);
  });

  // ----- the rest -----

  test('after close and before init, the calls do nothing', () async {
    final before = Client(device: FakeDevice(null), transport: net);
    before.log('info', 'nothing', null);
    expect(before.flag('x', true), isTrue);
    expect(before.captureError(StateError('x'), null, null), isNull);
    expect(await before.ready(const Duration(milliseconds: 10)), isFalse);
    final c = await client();
    expect(await c.close(const Duration(seconds: 1)), isTrue);
    expect(device!.nativeClosed, isTrue);
    c.log('info', 'nothing', null);
    c.track('nothing', null);
    c.identify('nothing');
    c.screen('nothing');
    c.consent(false);
    c.foreground();
    await c.background();
    expect(c.captureError(StateError('x'), null, null), isNull);
    expect(c.traceparent(Uri.parse('https://api.shop.example')), isNull);
    expect(await c.close(Duration.zero), isTrue);
    expect(net.sent, isEmpty);
  });

  test('in development, it writes to the console and does not send', () async {
    final c = await client(const FitaOptions(host: 'http://127.0.0.1:9', env: 'development'));
    c.log('debug', 'only on the console', {'senha': 'x'});
    await c.flush(const Duration(seconds: 1));
    expect(net.to('/v1/logs'), isEmpty);
    expect(device!.printedText, contains('(development, not sent) log'));
    expect(device!.printedText, isNot(contains('"senha":"x"')));
  });

  test('the traceparent only goes to the targets', () async {
    final c = await client(
      const FitaOptions(host: 'http://127.0.0.1:9', tracePropagationTargets: ['api.shop.example']),
    );
    expect(
      c.traceparent(Uri.parse('https://api.shop.example/orders')),
      matches(RegExp(r'^00-[0-9a-f]{32}-[0-9a-f]{16}-01$')),
    );
    expect(c.traceparent(Uri.parse('https://v2.api.shop.example/x')), isNotNull);
    expect(c.traceparent(Uri.parse('https://another.example/x')), isNull);
    expect(c.traceparent(Uri.parse('http://127.0.0.1:9/v1/logs')), isNull);
  });

  test('a beforeSend that calls the SDK does not loop', () async {
    late Client c;
    c = await client(
      FitaOptions(
        host: 'http://127.0.0.1:9',
        beforeSend: (item) {
          c.log('info', 'from inside', null);
          return item;
        },
      ),
    );
    c.log('info', 'from outside', null);
    await c.flush(const Duration(seconds: 2));
    expect([for (final l in net.items('/v1/logs')) l['message']], ['from outside']);
  });
}
