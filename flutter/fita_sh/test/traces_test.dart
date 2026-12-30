// The device's traces, from what happens in the app to the request Fita receives (contract/device_spans.json), with a
// fake device, a fake network and clocks of the test's own. The screens, which need Flutter's frames, are in
// `drawing_test.dart`, and the kinds of failure, in `failures_test.dart`.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fita_sh/fita_sh.dart';
import 'package:fita_sh/src/addresses.dart';
import 'package:fita_sh/src/client.dart';
import 'package:fita_sh/src/config.dart';
import 'package:fita_sh/src/guard.dart';
import 'package:fita_sh/src/redact.dart';
import 'package:fita_sh/src/settings.dart';
import 'package:fita_sh/src/store.dart';
import 'package:fita_sh/src/traces.dart';
import 'package:fita_sh/src/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_time.dart';
import 'fakes.dart';

const key = 'fita_br_pub_test1234567890';
const host = 'http://127.0.0.1:9';
const t0 = 1798459200000;
const api = 'https://api.shop.example';
const minute = Duration(minutes: 1);

Map<String, Object?>? contract() {
  final file = File('../../contract/device_spans.json');
  if (file.existsSync()) return jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  if (Platform.environment['FITA_CONTRACT'] == 'required') fail('no ${file.path}, and FITA_CONTRACT=required');
  return null;
}

List<Map<String, Object?>> listOf(Object? value) => (value! as List<Object?>).cast<Map<String, Object?>>();

/// The app on a phone whose time only goes by when the test says so. Without a folder, unless `dir` is given: the disk
/// does not follow the test's time.
class Phone {
  Phone(this.time, {Directory? dir}) : device = FakeDevice(dir) {
    net.settingsBody = '{"traces":{"sample_rate":1}}';
  }

  final FakeTime time;
  final FakeDevice device;
  final net = FakeTransport();
  late Client client = _new();

  Client _new() =>
      Client(device: device, transport: net, now: () => t0 + time.elapsed.inMilliseconds, clock: () => time.elapsed);

  bool open([FitaOptions? options]) {
    client = _new();
    bool? on;
    unawaited(client.init(key, options ?? optionsWith()).then((value) => on = value));
    time.elapse(const Duration(milliseconds: 1));
    return on!;
  }

  void consent(bool granted) {
    client.consent(granted);
    time.elapse(const Duration(milliseconds: 1));
  }

  /// A request that took [ms] and ended this way.
  String? request(String url, {int ms = 10, int status = 200, Object? error, bool cancelled = false}) {
    final request = client.request('get', Uri.parse(url));
    time.elapse(Duration(milliseconds: ms));
    if (cancelled) {
      request.cancelled();
    } else if (error != null) {
      request.failed(error);
    } else {
      request.answered(status);
    }
    time.elapse(const Duration(milliseconds: 1));
    return request.traceparent;
  }

  /// Everything that waits goes.
  void flush() {
    unawaited(client.flush(const Duration(seconds: 1)));
    time.elapse(const Duration(seconds: 6));
  }

  List<Object?> get names => [for (final span in net.spans) span['name']];
}

FitaOptions optionsWith({
  bool traces = true,
  FitaConsent consent = FitaConsent.granted,
  String? env,
  FitaItem? Function(FitaItem item)? beforeSend,
  List<Pattern> targets = const [],
  FitaRedact redact = const FitaRedact(),
}) => FitaOptions(
  host: host,
  traces: traces,
  consent: consent,
  env: env,
  beforeSend: beforeSend,
  tracePropagationTargets: targets,
  redact: redact,
);

/// A test in the time of [Phone].
void phoneTest(String name, void Function(Phone phone) body) =>
    test(name, () => FakeTime.run((time) => body(Phone(time))));

void main() {
  final c = contract();
  final skip = c == null ? 'outside the repository' : null;

  group('device_spans.json', () {
    test('what happened in the app becomes that span', () {
      for (final each in listOf(c!['cases'])) {
        final it = each['happened']! as Map<String, Object?>;
        final took = Duration(milliseconds: it['ms']! as int);
        final span = switch (it['kind']) {
          'app.start' => Span.start(cold: it['start'] == 'cold', startMs: t0, took: took, sessionId: 'visit0001'),
          'screen' => Span.screen(it['screen']! as String, startMs: t0, took: took, sessionId: 'visit0001'),
          _ => Span.request(
            it['method']! as String,
            it['url']! as String,
            screen: it['screen'] as String?,
            startMs: t0,
            took: took,
            sessionId: 'visit0001',
            status: it['status'] as int? ?? 0,
            failure: it['failure'] as String?,
          ),
        };
        final clean = redactItem('span', {'name': span!.name, 'attributes': span.attributes}, Policy());
        const ids = (traceId: '0af7651916cd43dd8448eb211c80319c', spanId: 'f17af17a00000001');
        expect(jsonDecode(utf8.decode(span.toOtlp(clean, ids))), each['span'], reason: '${each['name']}');
      }
    }, skip: skip);

    test('the two cleanings', () {
      for (final each in listOf(c!['urls'])) {
        expect(cleanAddress(each['input']! as String)?.url ?? '', each['expected'], reason: '${each['input']}');
      }
      for (final each in listOf(c['screens'])) {
        expect(screenTemplate(each['input']! as String), each['expected'], reason: '${each['input']}');
      }
    }, skip: skip);

    test('which spans go', () {
      for (final each in listOf((c!['sending']! as Map)['cases'])) {
        final sent = <SpanIds>[];
        final tracer = Tracer(isAllowed: () => true, send: (ids, _) => sent.add(ids))
          ..rate = (each['rate']! as num).toDouble();
        final span = Span.request(
          'GET',
          api,
          screen: null,
          startMs: t0,
          took: Duration.zero,
          sessionId: 'visit0001',
          status: each['error'] == true ? 503 : 200,
        );
        tracer.add(span, (traceId: each['trace_id']! as String, spanId: 'f17af17a00000001'));
        expect(sent.length, each['sent'] == true ? 1 : 0, reason: '$each');
      }
    }, skip: skip);

    for (final each in c == null ? const <Map<String, Object?>>[] : listOf((c['settings']! as Map)['cases'])) {
      phoneTest('how much to send: ${each['name']}', (phone) {
        final answer = each['answer'];
        if (answer == null) {
          phone.net.settingsStatus = 503;
        } else {
          expect(readRate(answer), (each['code']! as Map).isEmpty && each['consent'] == true ? each['rate'] : anything);
          phone.net.settingsBody = jsonEncode(answer);
        }
        phone.open(
          optionsWith(
            traces: (each['code']! as Map)['traces'] != false,
            consent: each['consent'] == true ? FitaConsent.granted : FitaConsent.pending,
          ),
        );
        // a failure goes at any rate above 0
        phone
          ..request('$api/a', status: 503)
          ..flush();
        expect(phone.names, (each['rate']! as num) > 0 ? ['GET /a'] : isEmpty);
      });
    }

    phoneTest('the request that takes them', (phone) {
      final envelope = c!['envelope']! as Map<String, Object?>;
      phone.open();
      phone
        ..request('$api/a')
        ..flush();
      final sent = phone.net.to(envelope['path']! as String).single;
      expect(sent.headers['authorization'], 'Bearer $key');
      expect(sent.headers['content-type'], envelope['content_type']);
      final resource = ((sent.json! as Map)['resourceSpans'] as List).single as Map<String, Object?>;
      final attributes = resource['resource']! as Map<String, Object?>;
      expect(
        {for (final name in (envelope['resource']! as Map).keys) name: attributeOf(attributes, '$name')},
        {
          'fita.device': 'app',
          'service.name': 'com.shop.app',
          'service.version': '2.14.1+42',
          'deployment.environment.name': 'production',
          'os.name': 'Android',
        },
      );
      expect(phone.net.spans.single['spanId'], startsWith(c['span_id_prefix']! as String));
      expect(phone.net.settingsAsked, ['$host${(((c['settings']! as Map)['path']) as String).split('<').first}$key']);
    });
  });

  group('the request', () {
    phoneTest('the header goes only to the targets, with the ids of the span; the span is there for all', (phone) {
      phone.open(optionsWith(targets: ['api.shop.example']));
      final header = phone.request('$api/a?token=abc', ms: 250);
      expect(phone.request('https://other.example/b'), isNull);
      phone.flush();
      final [a, b] = phone.net.spans;
      expect(header, '00-${a['traceId']}-${a['spanId']}-01');
      expect([a['name'], b['name']], ['GET /a', 'GET /b']);
      expect(
        BigInt.parse(a['endTimeUnixNano']! as String) - BigInt.parse(a['startTimeUnixNano']! as String),
        BigInt.from(250000000),
      );
    });

    phoneTest('the ones to Fita are nobody\'s', (phone) {
      phone.open(optionsWith(targets: ['*']));
      expect(phone.request('$host/v1/logs'), isNull);
      phone.flush();
      expect(phone.names, isEmpty);
    });

    phoneTest('it left from the screen the user was on when it went out', (phone) {
      phone.open();
      phone.client.screen('/order/8123');
      final request = phone.client.request('GET', Uri.parse('$api/a'));
      phone.client.screen('/home');
      request.answered(200);
      phone.flush();
      expect(attributeOf(phone.net.spans.single, 'fita.page'), '/order/:id');
    });

    phoneTest('only the first end counts, and without one nothing goes', (phone) {
      phone.open();
      phone.client.request('GET', Uri.parse('$api/never'));
      phone.client.request('GET', Uri.parse('$api/a'))
        ..cancelled()
        ..answered(200)
        ..failed(StateError('x'));
      phone.flush();
      expect(phone.names, ['GET /a']);
      expect(attributeOf(phone.net.spans.single, 'error.type'), 'abort');
      expect(phone.net.spans.single, isNot(contains('status')));
    });

    phoneTest('the name not found: the device says whether it had a way out', (phone) {
      phone.open();
      const lookup = SocketException("Failed host lookup: 'api.shop.example'", osError: OSError('no address', 7));
      for (final online in [true, false, null]) {
        phone.device.online = online;
        phone.request('$api/a', error: lookup);
      }
      phone.flush();
      expect([for (final span in phone.net.spans) attributeOf(span, 'error.type')], ['dns', 'offline', 'network']);
      expect([for (final span in phone.net.spans) (span['status']! as Map)['code']], [2, 2, 2]);
    });

    phoneTest('an address that is not HTTP is no span', (phone) {
      phone.open();
      phone
        ..request('file:///etc/passwd')
        ..flush();
      expect(phone.names, isEmpty);
    });
  });

  group('the app\'s start', () {
    phoneTest('each one the native part measures goes, also before Fita answers', (phone) {
      phone.net.offline = true;
      phone.open();
      phone.device.started(ms: 812, at: t0 - 700);
      phone.time.elapse(minute);
      phone.net.offline = false;
      phone.time.elapse(minute);
      phone.device.started(ms: 240, cold: false, at: t0 + 5);
      phone.flush();
      expect(
        [for (final span in phone.net.spans) (span['name'], span['startTimeUnixNano'])],
        [('app.start cold', '${t0 - 700}000000'), ('app.start warm', '${t0 + 5}000000')],
      );
    });

    phoneTest('a time that says nothing does not go, and the next one does', (phone) {
      phone.open();
      for (final (ms, cold) in [(60001, true), (10001, false), (300, false)]) {
        phone.device.started(ms: ms, cold: cold);
        phone.time.flushMicrotasks();
      }
      phone.flush();
      expect(phone.names, ['app.start warm']);
    });

    phoneTest('a native part that does not measure it is not asked again', (phone) {
      phone.open();
      phone.device.waitingStart!.complete(null);
      phone.flush();
      expect([phone.device.startsAsked, phone.names], [1, isEmpty]);
      expect(phone.device.printed, isEmpty);
    });

    phoneTest('without consent it does not go, not even later', (phone) {
      phone.open(optionsWith(consent: FitaConsent.pending));
      phone.device.started(ms: 812);
      phone.time.flushMicrotasks();
      phone
        ..consent(true)
        ..flush();
      expect(phone.names, isEmpty);
    });

    phoneTest('after close, nothing', (phone) {
      phone.open();
      unawaited(phone.client.close(Duration.zero));
      phone.time.elapse(minute);
      phone.device.started(ms: 300);
      phone.client.drawn(Duration.zero);
      phone.time.elapse(minute);
      expect([phone.device.startsAsked, phone.names, phone.device.drawnAgo], [1, isEmpty, isEmpty]);
    });

    phoneTest('the native part is told of the first frame', (phone) {
      phone.open();
      phone.client
        ..drawn(const Duration(milliseconds: 7))
        ..drawn(null);
      expect(phone.device.drawnAgo, const [Duration(milliseconds: 7), null]);
    });
  });

  group('how much to send', () {
    for (final (what, options, os) in [
      ('off in the code', optionsWith(traces: false), 'Android'),
      ('in development', optionsWith(env: 'development'), 'Android'),
      ('on a computer', optionsWith(), null),
      ('on another system', optionsWith(), 'Mac OS X'),
    ]) {
      phoneTest('$what, nothing is asked and nothing goes', (phone) {
        phone.device.os = os;
        phone.open(options);
        phone.device.started(ms: 300);
        phone
          ..request('$api/a', status: 503)
          ..flush();
        expect(
          [phone.net.settingsAsked, phone.names, phone.client.measures, phone.device.startsAsked],
          [isEmpty, isEmpty, isFalse, 0],
        );
        expect(phone.device.printedText, isNot(contains('span')));
      });
    }

    phoneTest('off in the code or in Fita, the header is still there', (phone) {
      phone.open(optionsWith(traces: false, targets: ['api.shop.example']));
      expect(phone.request('$api/a'), matches(r'^00-[0-9a-f]{32}-f17af17a[0-9a-f]{8}-01$'));
    });

    phoneTest('at 0, nothing is measured; the rest goes on', (phone) {
      phone.net.settingsBody = '{"traces":{"sample_rate":0}}';
      phone.open();
      phone.client.log('info', 'x', null);
      phone
        ..request('$api/a', status: 503)
        ..flush();
      expect([phone.names, phone.client.measures], [isEmpty, isFalse]);
      expect(phone.net.items('/v1/logs'), hasLength(1));
    });

    phoneTest('the first ones wait for the answer, up to 30; it is asked again more and more slowly', (phone) {
      phone.net.settingsStatus = 503;
      phone.open();
      for (var i = 0; i < 40; i++) {
        phone.request('$api/r$i', ms: 0);
      }
      phone.time.elapse(const Duration(seconds: 8));
      expect(phone.net.settingsAsked, hasLength(4), reason: 'now, and after 1, 2 and 4 s');
      expect(phone.names, isEmpty);
      phone.net.settingsStatus = 200;
      phone.time.elapse(minute);
      phone.flush();
      expect(phone.names, [for (var i = 0; i < 30; i++) 'GET /r$i']);
      expect(phone.net.settingsAsked, hasLength(5));
    });

    phoneTest('an answer that never comes is another try', (phone) {
      phone.net.settingsDelay = const Duration(seconds: 30);
      phone.open();
      phone.time.elapse(const Duration(seconds: 12));
      expect(phone.net.settingsAsked, hasLength(2));
    });

    for (final status in [301, 401, 403, 404]) {
      phoneTest('refused with a $status: off until the next launch, without a word', (phone) {
        phone.net.settingsStatus = status;
        phone.open();
        phone.request('$api/a', status: 503);
        phone.net.settingsStatus = 200;
        phone.time.elapse(minute * 10);
        phone.client.foreground();
        phone
          ..request('$api/b', status: 503)
          ..flush();
        expect([phone.net.settingsAsked.length, phone.names, phone.device.printed], [1, isEmpty, isEmpty]);
      });
    }

    phoneTest('the answer is good for 5 minutes; then the next span and coming back ask again', (phone) {
      phone.open();
      phone.time.elapse(minute * 4);
      phone.client.foreground();
      phone.time.elapse(const Duration(seconds: 1));
      expect(phone.net.settingsAsked, hasLength(1));
      phone.time.elapse(minute);
      phone.net.settingsBody = '{"traces":{"sample_rate":0}}';
      phone.request('$api/a');
      expect(phone.net.settingsAsked, hasLength(2));
      phone
        ..request('$api/b', status: 503)
        ..flush();
      expect(phone.names, isEmpty, reason: 'turned off in Fita: what waited is thrown away');
      phone.time.elapse(minute * 5);
      phone.net.settingsBody = '{"traces":{"sample_rate":1}}';
      phone.client.foreground();
      phone.time.elapse(const Duration(seconds: 1));
      phone
        ..request('$api/c')
        ..flush();
      expect(phone.names, ['GET /c']);
    });

    test('what the answer says', () {
      for (final (body, rate) in [
        (
          {
            'traces': {'sample_rate': 0.25},
          },
          0.25,
        ),
        (
          {
            'traces': {'sample_rate': 1},
          },
          1.0,
        ),
        (
          {
            'traces': {'sample_rate': 1.5},
          },
          0.0,
        ),
        (
          {
            'traces': {'sample_rate': -1},
          },
          0.0,
        ),
        (
          {
            'traces': {'sample_rate': '1'},
          },
          0.0,
        ),
        (<Object?>[], 0.0),
        (null, 0.0),
      ]) {
        expect(readRate(body), rate, reason: '$body');
      }
      expect(isSampled('0' * 32, double.nan), isFalse);
      expect(isSampled('0' * 32, 0.000001), isTrue);
      expect(isSampled('f' * 32, 0.999), isFalse);
    });
  });

  group('consent', () {
    phoneTest('without it, nothing is asked nor goes; with it, only what happens from then on', (phone) {
      phone.open(optionsWith(consent: FitaConsent.pending));
      phone.request('$api/before', status: 503);
      expect(phone.net.settingsAsked, isEmpty);
      phone.consent(true);
      phone
        ..request('$api/after')
        ..flush();
      expect(phone.names, ['GET /after']);
    });

    phoneTest('withdrawn, what waited is thrown away, for the answer and in the queue', (phone) {
      phone.net.settingsStatus = 503;
      phone.open();
      phone
        ..request('$api/held')
        ..consent(false);
      phone.net.settingsStatus = 200;
      phone.time.elapse(minute);
      phone
        ..consent(true)
        ..time.elapse(minute)
        ..request('$api/queued')
        ..consent(false)
        ..flush();
      expect([phone.names, phone.client.pending], [isEmpty, 0]);
      phone
        ..consent(true)
        ..request('$api/again')
        ..flush();
      expect(phone.names, ['GET /again']);
    });

    phoneTest('withdrawn while a request is out, or while the device is asked: nothing', (phone) {
      phone.open();
      final request = phone.client.request('GET', Uri.parse('$api/a'));
      phone.consent(false);
      request.answered(200);
      phone.consent(true);
      phone.client.request('GET', Uri.parse('$api/b')).failed(const SocketException('Failed host lookup'));
      phone.client.consent(false);
      phone.flush();
      expect(phone.names, isEmpty);
    });
  });

  group('the queue', () {
    phoneTest('they gather for 5 s, in one request', (phone) {
      phone.open();
      phone
        ..request('$api/a')
        ..time.elapse(const Duration(seconds: 3))
        ..request('$api/b');
      expect(phone.names, isEmpty);
      phone.time.elapse(const Duration(seconds: 3));
      expect(phone.names, ['GET /a', 'GET /b']);
      expect(phone.net.to('/v1/traces'), hasLength(1));
    });

    phoneTest('within Fita\'s limits: 100 spans and 64 KB a request', (phone) {
      phone.open();
      for (var i = 0; i < 250; i++) {
        phone.request('$api/${List.filled(60, 'piece').join('/')}/$i', ms: 0);
      }
      phone.flush();
      expect(phone.names, hasLength(250));
      for (final sent in phone.net.to('/v1/traces')) {
        expect(spansOf(sent.json).length, lessThanOrEqualTo(100));
        expect(utf8.encode(sent.body).length, lessThanOrEqualTo(65536));
      }
    });

    phoneTest('offline they wait, up to 512 KB, the failed ones last; the errors do not lose their place', (phone) {
      phone.open();
      phone.net.offline = true;
      phone.client.captureError(StateError('x'), StackTrace.current, null);
      phone.request('$api/failed', status: 503);
      for (var i = 0; i < 1500; i++) {
        phone.request('$api/${List.filled(60, 'piece').join('/')}/$i', ms: 0);
      }
      expect(phone.client.pending, lessThan(1000));
      expect(phone.device.printedText, contains('the traces queue is full'));
      phone.net.offline = false;
      phone.time.elapse(minute * 6);
      expect(phone.net.errors, hasLength(1));
      expect(phone.names, contains('GET /failed'));
      expect(phone.names, contains(endsWith('/1499')));
    });

    phoneTest('Fita refuses them: 403 turns them off; the project\'s own switch, without a warning', (phone) {
      for (final (status, code, warned, isOn) in [
        (403, 'public_key', false, false),
        (403, 'plan', true, false),
        (400, 'http_400', true, true),
      ]) {
        phone.net.results['/v1/traces'] = SendResult(false, false, status: status, code: code);
        phone.device.printed.clear();
        phone.open();
        phone
          ..request('$api/a')
          ..flush();
        expect((phone.device.printed.isNotEmpty, phone.client.measures), (warned, isOn), reason: code);
      }
    });

    test('what was not sent waits on the device for the next launch, and only goes after Fita\'s answer', () async {
      final tmp = Directory.systemTemp.createTempSync('fita-traces-');
      addTearDown(() => deleteFolder(tmp));
      final folder = Directory('${tmp.path}/traces');
      // the disk may still be writing when `close(0)` ends
      Future<bool> stored() => eventually(() => folder.existsSync() && folder.listSync().length == 1);
      final net = FakeTransport()..settingsBody = '{"traces":{"sample_rate":1}}';
      final device = FakeDevice(tmp);
      var now = t0;
      Future<Client> open([FitaOptions? options]) async {
        final client = Client(device: device, transport: net, now: () => now);
        addTearDown(() => client.close(Duration.zero));
        expect(await client.init(key, options ?? optionsWith()), isTrue);
        return client;
      }

      var client = await open();
      await eventually(() => net.settingsAsked.isNotEmpty);
      await Future<void>.delayed(Duration.zero);
      net.offline = true;
      client.request('GET', Uri.parse('$api/stored')).answered(200);
      await client.close(Duration.zero);
      expect(await stored(), isTrue);

      // 5 minutes have not passed: the stored answer is enough
      net.offline = false;
      client = await open();
      expect(await eventually(() => net.spans.isNotEmpty), isTrue);
      expect(net.spans.single['name'], 'GET /stored');
      expect(net.settingsAsked, hasLength(1));
      net.offline = true;
      client.request('GET', Uri.parse('$api/second')).answered(200);
      await client.close(Duration.zero);
      expect(await stored(), isTrue);

      // past them, with no answer, it stays where it is; consent withdrawn deletes it
      now += 6 * 60000;
      client = await open();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(folder.listSync(), hasLength(1));
      client.consent(false);
      expect(await eventually(() => !folder.existsSync()), isTrue);
      expect(net.spans, hasLength(1));
      await client.close(Duration.zero);

      // turned off in the code, what an older version left goes away
      File('${folder.path}/$now-00000001-1-1.json').createSync(recursive: true);
      await open(optionsWith(traces: false));
      expect(await eventually(() => !folder.existsSync()), isTrue);
    });

    test('the stored answer is only good for the same key and host, and for a time that has passed', () async {
      final tmp = Directory.systemTemp.createTempSync('fita-settings-');
      addTearDown(() => deleteFolder(tmp));
      final store = Store(tmp);
      final device = FakeDevice(tmp);
      final guard = Guard(device, () => t0);
      final config = (await Config.read(key, optionsWith(), const {}, device, guard))!;
      for (final (saved, isGood) in [
        (
          {
            'key': key,
            'host': host,
            'at': t0 - 1000,
            'traces': {'sample_rate': 1},
          },
          true,
        ),
        (
          {
            'key': 'another',
            'host': host,
            'at': t0 - 1000,
            'traces': {'sample_rate': 1},
          },
          false,
        ),
        (
          {
            'key': key,
            'host': 'https://another.example',
            'at': t0 - 1000,
            'traces': {'sample_rate': 1},
          },
          false,
        ),
        (
          {
            'key': key,
            'host': host,
            'at': t0 + 1000,
            'traces': {'sample_rate': 1},
          },
          false,
        ),
        (
          {
            'key': key,
            'host': host,
            'at': 'x',
            'traces': {'sample_rate': 1},
          },
          false,
        ),
        (
          {
            'key': key,
            'host': host,
            'at': t0 - 1000,
            'traces': {'sample_rate': 'x'},
          },
          true,
        ),
      ]) {
        await store.write('app', jsonEncode(saved));
        final net = FakeTransport();
        final rates = <double>[];
        final listener = _Rates(rates);
        Settings(config, store, net, guard, () => t0)
          ..listen(listener)
          ..refresh();
        await eventually(() => rates.isNotEmpty);
        expect(
          [rates.single, net.settingsAsked.length],
          [(saved['traces']! as Map)['sample_rate'] == 1 && isGood ? 1 : 0, isGood ? 0 : 1],
          reason: '$saved',
        );
      }
    });
  });

  group('the app never notices', () {
    phoneTest('errors, logs and events are the same with the traces on and off', (phone) {
      List<Object?> run({required bool traces}) {
        phone.net.sent.clear();
        phone.open(optionsWith(traces: traces));
        phone.client
          ..log('info', 'charging', {'order': 7})
          ..track('purchased', null)
          ..captureError(StateError('gateway down'), StackTrace.empty, null);
        phone
          ..request('$api/a')
          ..flush();
        const own = {'dt', 'event_id', 'timestamp', 'session_id', 'visitor_id'};
        Map<String, Object?> bare(Map<String, Object?> item) => {
          for (final e in item.entries)
            if (!own.contains(e.key)) e.key: e.value,
        };
        return [
          for (final path in ['/v1/logs', '/v1/events']) phone.net.items(path).map(bare).toList(),
          phone.net.errors.map(bare).toList(),
        ];
      }

      final off = run(traces: false);
      expect(phone.names, isEmpty);
      expect(run(traces: true), off);
      expect(phone.names, hasLength(1));
    });

    phoneTest('beforeSend sees the span, changes it or drops it, and cannot change its ids; redaction runs after', (
      phone,
    ) {
      phone.open(
        optionsWith(
          redact: const FitaRedact(fields: ['fita.page']),
          targets: ['api.shop.example'],
          beforeSend: (item) {
            if (item.kind != 'span') return item;
            expect(item.data.keys, ['name', 'attributes']);
            if (item.data['name'] == 'GET /drop') return null;
            if (item.data['name'] == 'GET /broken') return item..data = {'attributes': 7};
            item.data['traceId'] = 'mine';
            (item.data['attributes']! as Map<String, Object?>)['plan'] = 'pro';
            return item;
          },
        ),
      );
      phone.client.screen('/cart');
      final header = phone.request('$api/keep');
      phone
        ..request('$api/drop')
        ..request('$api/broken')
        ..flush();
      final [kept, broken] = phone.net.spans;
      expect(header, contains(kept['traceId']! as String));
      expect([attributeOf(kept, 'plan'), attributeOf(kept, 'fita.page')], ['pro', '[redacted]']);
      expect([broken['name'], broken['attributes']], ['', isEmpty]);
    });

    phoneTest('before init and after close, a request still answers', (phone) {
      expect(phone.request('$api/a'), isNull);
      phone.open(optionsWith(targets: ['*']));
      unawaited(phone.client.close(Duration.zero));
      phone.time.elapse(minute);
      expect(phone.request('$api/a'), isNull);
    });

    test('the visit\'s id is never taken for something else', () {
      for (var i = 0; i < 2000; i++) {
        final id = newIds().traceId.substring(0, 22);
        final clean = redactItem('span', {
          'name': 'x',
          'attributes': <String, Object?>{'session.id': id},
        }, Policy());
        expect((clean['attributes']! as Map)['session.id'], id);
      }
    });
  });
}

class _Rates implements SettingsListener {
  _Rates(this.seen);

  final List<double> seen;

  @override
  bool get isWanted => true;

  @override
  void answered(Map<Object?, Object?> answer) => seen.add(readRate(answer));

  @override
  void refused() => fail('refused');
}
