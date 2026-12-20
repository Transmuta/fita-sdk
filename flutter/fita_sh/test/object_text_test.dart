// The object the app turned into text, through every door a text goes out by, and the cap on a log's fields. The
// rule's cases are in `contract/redact.json`; here, the way Dart writes its own.

import 'dart:convert';

import 'package:fita_sh/fita_sh.dart';
import 'package:fita_sh/src/client.dart';
import 'package:fita_sh/src/redact.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

const _secret = 's3cret';

class _User {
  const _User();

  @override
  String toString() => 'User(name: ana, senha: $_secret, id: 7)';
}

enum _Login {
  ok('senha: $_secret');

  const _Login(this.text);

  final String text;
}

const _map = <String, Object?>{'senha': _secret, 'id': 7};

// everything an app usually puts in the middle of a sentence
final _text = 'login ${const _User()} $_map ${(id: 7, senha: _secret)} ${jsonEncode(_map)} ${_map.entries.first}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeTransport net;
  late Client c;

  setUp(() async {
    net = FakeTransport();
    c = Client(device: FakeDevice(null), transport: net);
    const options = FitaOptions(host: 'http://127.0.0.1:9', release: '9.1');
    expect(await c.init('fita_br_pub_test1234567890', options), isTrue);
  });
  tearDown(() => c.close(Duration.zero));

  Future<Map<String, Object?>> theLog() async {
    expect(await c.flush(const Duration(seconds: 5)), isTrue);
    return net.items('/v1/logs').single;
  }

  test('how Dart writes an object', () {
    expect(
      redactText(_text, Policy()),
      'login User(name: ana, senha: [redacted], id: 7) {senha: [redacted], id: 7} (id: 7, senha: [redacted]) '
      '{"senha":"[redacted]","id":7} MapEntry(senha: [redacted])',
    );
  });

  test('the password in an object does not go out through any door', () async {
    final fields = <String, Object?>{
      'text': _text,
      'object': const _User(),
      'list': const [_User()],
      'record': (id: 7, senha: _secret),
      'enum': _Login.ok,
      'error': StateError(_text),
      _text: 1,
    };
    c
      ..log('info', _text, fields)
      ..log('info', const _User(), null, 'logging')
      ..log('info', const [_User()], null, 'logging')
      ..log('info', _Login.ok, null, 'logging')
      ..captureError(StateError(_text), null, fields)
      ..captureError(const _User(), null, null)
      ..uncaught(FlutterError(_text), null, 'FlutterError')
      ..track(_text, fields)
      ..screen(_text);
    expect(await c.flush(const Duration(seconds: 5)), isTrue);
    expect(net.items('/v1/logs'), hasLength(4));
    expect(net.errors, hasLength(3));
    expect(net.items('/v1/events'), hasLength(2));
    for (final s in net.sent) {
      expect(s.body, isNot(contains(_secret)));
    }
  });

  test('a password with a comma is hidden whole in a map used as the message', () async {
    c.log('info', const {'senha': 'part1, part2', 'id': 7}, null, 'logging');
    expect((await theLog())['message'], '{senha: [redacted], id: 7}');
  });

  test('the cap of 200 fields is only for the app\'s fields', () async {
    expect(await c.ready(const Duration(seconds: 5)), isTrue);
    c.identify('u_1');
    expect(await c.ready(const Duration(seconds: 5)), isTrue);
    expect(c.flag('new-checkout', false), isTrue);
    c
      ..screen('Cart')
      ..log('info', 'the message', {'logger': 'app', for (var i = 0; i < 250; i++) 'a$i': i, 'level': 'the app\'s'});
    final log = await theLog();
    expect(log, containsPair('message', 'the message'));
    expect(log, containsPair('level', 'info'));
    expect(log, containsPair('release', '9.1'));
    expect(log, containsPair('user_id', 'u_1'));
    expect(log, containsPair('flag.new-checkout', 'on'));
    expect(log, containsPair('logger', 'app'));
    expect(log, containsPair('screen', '/Cart'));
    expect(log.keys, containsAll(['dt', 'service', 'env', 'a199']));
    expect(log.keys, isNot(contains('a200')));
    expect(log, hasLength(200 + 10));
  });

  test('a log with more fields than the SDK reads still carries the SDK\'s own', () async {
    c.log('info', 'the message', {for (var i = 0; i < 20000; i++) 'a$i': i});
    expect(await theLog(), allOf(containsPair('message', 'the message'), contains('dt'), contains('a199')));
  });

  test('inside a field, the cap counts every name', () {
    final inner = {for (var i = 0; i < 250; i++) 'a$i': i, 'message': 'the app\'s'};
    expect(redactItem('log', {'body': inner}, Policy())['body'], hasLength(200));
  });
}
