// What the app passes can throw when read (a `toString`, a custom map, an error's message), be endless or keep a
// password where redaction did not look. None of this comes back to the app, and the item goes out without what cannot
// be read and without what cannot go out.

import 'dart:collection';

import 'package:fita_sh/fita_sh.dart';
import 'package:fita_sh/src/client.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

const _readable = {'order': 7};

/// A map of the app's in which only one field cannot be read, like one that fetches the value on the spot.
class _Lazy extends MapBase<String, Object?> {
  @override
  Iterable<String> get keys => const ['before', 'customer', 'after'];

  @override
  Object? operator [](Object? key) => key == 'customer' ? throw StateError('cannot be read') : 7;

  @override
  void operator []=(String key, Object? value) {}

  @override
  void clear() {}

  @override
  Object? remove(Object? key) => null;
}

/// One of which not even the first name can be read.
class _Dead extends _Lazy {
  @override
  Iterable<String> get keys => throw StateError('cannot be read');
}

/// An endless one.
class _Endless extends _Lazy {
  @override
  Iterable<String> get keys => Iterable<String>.generate(1 << 40, (i) => 'field$i');

  @override
  Object? operator [](Object? key) => 7;
}

class _Mute {
  @override
  String toString() => throw StateError('cannot be read');
}

/// Not even its type can be read: it is what the SDK's own warning would show.
class _Hostile extends _Mute implements Exception {
  @override
  Type get runtimeType => throw _Hostile();

  Object get cause => throw _Hostile();
}

void main() {
  late FakeTransport net;
  late FakeDevice device;
  late Client c;

  Future<void> start([FitaItem? Function(FitaItem item)? beforeSend]) async {
    net = FakeTransport();
    device = FakeDevice(null);
    c = Client(device: device, transport: net);
    addTearDown(() => c.close(Duration.zero));
    final options = FitaOptions(host: 'http://127.0.0.1:9', beforeSend: beforeSend);
    expect(await c.init('fita_br_pub_test1234567890', options), isTrue);
  }

  setUp(start);

  Future<Map<String, Object?>> theLog() async {
    expect(await c.flush(const Duration(seconds: 5)), isTrue);
    return net.items('/v1/logs').single;
  }

  Future<Map<String, Object?>> theError() async {
    expect(await c.flush(const Duration(seconds: 5)), isTrue);
    return net.errors.single;
  }

  Map<Object?, Object?> lastValue(Map<String, Object?> event) =>
      ((event['exception']! as Map)['values'] as List).last as Map;

  test(
    'only the field that cannot be read is lost, in the log, the event, the error and inside another field',
    () async {
      const expected = {'before': 7, 'customer': '[unreadable]', 'after': 7};
      c
        ..log('info', 'charging', _Lazy())
        ..track('purchased', _Lazy())
        ..captureError(StateError('x'), null, {'inside': _Lazy()});
      final log = await theLog();
      expect({for (final name in expected.keys) name: log[name]}, expected);
      expect(log['message'], 'charging');
      expect(net.items('/v1/events').single['properties'], expected);
      expect(net.errors.single['extra'], {'inside': expected});
      expect(device.printed, isEmpty);
    },
  );

  test('a whole map that cannot be read: the item goes out without the fields', () async {
    c
      ..log('info', 'charging', _Dead())
      ..track('purchased', _Dead())
      ..captureError(StateError('x'), null, {'inside': _Dead(), ..._readable});
    expect((await theLog())['message'], 'charging');
    expect(net.items('/v1/events').single['properties'], isEmpty);
    expect(net.errors.single['extra'], {'inside': '[unreadable]', ..._readable});
  });

  test('an endless map and list, and what is inside itself, do not hold up the app', () async {
    final cyclic = <Object?>[1];
    cyclic.add({'back': cyclic});
    c.log('info', 'charging', _Endless());
    expect((await theLog())['field0'], 7);
    net.sent.clear();
    c.log('info', 'charging', {'map': _Endless(), 'list': Iterable<int>.generate(1 << 40), 'cycle': cyclic});
    final log = await theLog();
    expect(log['map'], hasLength(200));
    expect(log['list'], hasLength(100));
    expect(log['cycle'], [
      1,
      {'back': '[circular]'},
    ]);
  });

  test('an object that does not become text goes out with the type\'s name', () async {
    c.log('info', 'charging', {'mute': _Mute(), 'hostile': _Hostile(), ..._readable});
    final log = await theLog();
    expect(log['mute'], '<_Mute>');
    expect(log['hostile'], {'name': 'Error', 'message': '<?>'});
    expect(log['order'], 7);
  });

  test('Dart\'s types become what JSON accepts', () async {
    c.log('info', 'types', {
      'date': DateTime.utc(2026, 12, 19, 10),
      'duration': const Duration(milliseconds: 1500),
      'address': Uri.parse('https://shop.example/?token=abc'),
      'big': BigInt.two.pow(80),
      'state': FitaConsent.granted,
      'infinite': double.infinity,
    });
    final log = await theLog();
    expect(log['date'], '2026-12-19T10:00:00.000Z');
    expect(log['duration'], 1.5);
    expect(log['address'], 'https://shop.example/?token=[redacted]');
    expect(log['big'], '1208925819614629174706176');
    expect(log['state'], 'granted');
    expect(log['infinite'], 'Infinity');
  });

  test('an error that cannot be read is still sent', () async {
    expect(c.captureError(_Hostile(), null, _readable), matches(RegExp(r'^[0-9a-f]{32}$')));
    final event = await theError();
    expect(lastValue(event), containsPair('type', 'Error'));
    expect(event['extra'], _readable);
  });

  test('a beforeSend that throws something that cannot even be read does not lose the item', () async {
    await start((item) => throw _Hostile());
    c.log('info', 'charging', {..._readable, 'senha': 'must-not-leak'});
    final log = await theLog();
    expect(log['order'], 7);
    expect(log['senha'], '[redacted]');
    expect(device.printedText, contains('beforeSend threw'));
  });

  test('the map beforeSend puts in its place is the app\'s too', () async {
    await start((item) => item..data = {...item.data, 'contexts': _Lazy(), 'debug_meta': _Lazy()});
    c.captureError(StateError('x'), null, null);
    expect((await theError())['contexts'], containsPair('customer', '[unreadable]'));
  });

  test('a toString that calls the SDK does not loop', () async {
    c.log('info', 'charging', {'curious': _Curious(c)});
    expect((await theLog())['curious'], 'flag: false');
  });

  group('the password does not go out', () {
    const secret = {'order': 7, 'senha': 'must-not-leak'};

    tearDown(() {
      for (final s in net.sent) {
        expect(s.body, isNot(contains('must-not-leak')));
      }
    });

    test('in an object used as the message', () async {
      c.log('info', secret, null, 'logging');
      expect((await theLog())['message'], '{order: 7, senha: [redacted]}');
      net.sent.clear();
      c.log('info', const [secret], null, 'logging');
      expect((await theLog())['message'], '[{order: 7, senha: [redacted]}]');
    });

    for (final (what, error) in [
      ('thrown in place of the error', secret),
      ('in the message of an Exception', Exception(secret)),
      ('in that of an ArgumentError', ArgumentError(secret)),
      ('in that of an AssertionError', AssertionError(secret)),
    ]) {
      test('in an object $what', () async {
        c
          ..captureError(error, null, null)
          ..log('error', 'failed', {'error': error});
        expect(lastValue(await theError()), containsPair('value', '{order: 7, senha: [redacted]}'));
        expect('${net.items('/v1/logs').single['error']}', contains('senha: [redacted]'));
      });
    }

    test('in a very deep field', () async {
      Object? deep = secret;
      for (var i = 0; i < 30; i++) {
        deep = i.isEven ? {'n': deep} : [deep];
      }
      c.log('info', 'deep', {'n': deep});
      expect('${(await theLog())['n']}', contains('[…]'));
    });
  });

  test('the message of Dart\'s errors still has no prefix', () async {
    for (final (error, value) in [
      (UnsupportedError('not possible'), 'not possible'),
      (UnimplementedError('later'), 'later'),
      (const FormatException('crooked', 'x', 0), 'crooked'),
      (ArgumentError(), 'Invalid argument(s)'),
      (RangeError.range(9, 0, 3, 'i'), 'Invalid value'),
      (AssertionError(), 'Assertion failed'),
      (Exception(), 'Exception'),
    ]) {
      net.sent.clear();
      c.captureError(error, null, null);
      expect(lastValue(await theError()), containsPair('value', value));
    }
  });
}

class _Curious {
  _Curious(this._client);

  final Client _client;

  @override
  String toString() => 'flag: ${_client.flag('new-checkout', false)}';
}
