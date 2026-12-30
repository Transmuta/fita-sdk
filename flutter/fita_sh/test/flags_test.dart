// The flags: what Fita answers (or rejects), what is saved, who is in the app, and what they say after `close`.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fita_sh/fita_sh.dart';
import 'package:fita_sh/src/client.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

const _wait = Duration(seconds: 5);

void main() {
  late Directory tmp;
  late FakeTransport net;
  late FakeDevice device;
  final clients = <Client>[];

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('fita-flags-');
    net = FakeTransport();
    device = FakeDevice(tmp);
  });
  tearDown(() async {
    for (final c in clients) {
      await c.close(Duration.zero);
    }
    clients.clear();
    await deleteFolder(tmp);
  });

  Future<Client> start({
    int Function()? now,
    FitaConsent consent = FitaConsent.granted,
    FitaItem? Function(FitaItem item)? beforeSend,
  }) async {
    final c = Client(device: device, transport: net, now: now);
    clients.add(c);
    final options = FitaOptions(host: 'http://127.0.0.1:9', consent: consent, beforeSend: beforeSend);
    expect(await c.init('fita_br_pub_test1234567890', options), isTrue);
    return c;
  }

  test('after close, the last answers apply, and nothing else goes out', () async {
    final seen = <String>[];
    final c = await start(
      beforeSend: (item) {
        seen.add(item.kind);
        return item;
      },
    );
    expect(await c.ready(_wait), isTrue);
    expect(await c.close(_wait), isTrue);
    seen.clear();
    final scopes = device.scopes.length;
    expect(c.flag('new-checkout', false), isTrue);
    expect(c.variant('price', 'a'), 'b');
    expect(c.flag('does-not-exist', true), isTrue);
    expect(await c.ready(_wait), isTrue);
    expect(net.to('/v1/events'), isEmpty, reason: 'no exposure');
    expect(seen, isEmpty, reason: 'not even to beforeSend');
    expect(device.scopes, hasLength(scopes));
  });

  test('close releases whoever is waiting on ready', () async {
    net.offline = true;
    final c = await start();
    final waiting = c.ready(const Duration(minutes: 10));
    await c.close(Duration.zero);
    expect(await waiting.timeout(_wait), isFalse);
    expect(await c.ready(_wait), isFalse);
    expect(c.flag('new-checkout', true), isTrue, reason: 'with no answer at all, the fallback');
  });

  test('a huge timeout in ready waits for the answer', () async {
    net.flagsDelay = const Duration(milliseconds: 50);
    final c = await start();
    expect(await c.ready(const Duration(days: 100000000)), isTrue);
  });

  for (final (status, warning) in [
    (401, 'the flags were rejected (401)'),
    (403, 'the flags were rejected (403)'),
    (302, 'redirect (302)'),
    (404, null),
  ]) {
    test('a $status is not repeated${warning == null ? '' : ', and warns'}', () async {
      net.flagsStatus = status;
      final c = await start();
      expect(await c.ready(const Duration(milliseconds: 1300)), isFalse);
      expect(net.flagRequests, hasLength(1));
      expect(device.printedText, warning == null ? isEmpty : contains(warning));
    });
  }

  test('a 503, an answer that is too big and one that cannot be read try again', () async {
    for (final broken in [() => net.flagsStatus = 503, () => net.flagsTooBig = true, () => net.flagsBody = '<html>']) {
      net = FakeTransport();
      final good = net.flagsBody;
      broken();
      final c = await start(consent: FitaConsent.pending);
      expect(await eventually(() => net.flagRequests.isNotEmpty), isTrue);
      net
        ..flagsStatus = 200
        ..flagsTooBig = false
        ..flagsBody = good;
      expect(await c.ready(_wait), isTrue);
      expect(net.flagRequests, hasLength(2));
    }
  });

  test('what does not have the shape of an answer is left out, and the rest applies', () async {
    net.flagsBody = '{"flags":{"a":7,"b":{"variant":1},"c":{"variant":"on","value":3}}}';
    final c = await start();
    expect(await c.ready(_wait), isTrue);
    expect([for (final name in 'abc'.split('')) c.variant(name, 'fallback')], ['fallback', 'fallback', 'on']);
  });

  test('the user changed in the middle of the fetch: their answer applies', () async {
    net.flagsDelay = const Duration(milliseconds: 100);
    final c = await start();
    expect(await eventually(() => net.flagRequests.length == 1), isTrue);
    c.identify('u_4932');
    net.flagsBody = '{"flags":{"price":{"variant":"c","value":""}}}';
    expect(await c.ready(_wait), isTrue);
    expect(net.flagRequests, hasLength(2));
    expect(c.variant('price', 'a'), 'c');
  });

  test('the ones saved for another user, from more than 24 h ago or that cannot be read do not apply', () async {
    net.offline = true;
    final now = DateTime.now().millisecondsSinceEpoch;
    File('${tmp.path}/visitor').writeAsStringSync('visitor1234');
    String saved(String key, int at) => jsonEncode({
      'key': key,
      'at': at,
      'flags': {
        'price': {'variant': 'b', 'value': ''},
      },
    });
    for (final (what, text, variant) in [
      ('the good ones', saved('production:visitor1234', now - 1000), 'b'),
      ('from another user', saved('production:u_1', now - 1000), 'a'),
      ('old', saved('production:visitor1234', now - const Duration(hours: 25).inMilliseconds), 'a'),
      ('from the future', saved('production:visitor1234', now + 60000000), 'a'),
      ('half written', '{"key":', 'a'),
    ]) {
      File('${tmp.path}/flags').writeAsStringSync(text);
      expect((await start()).variant('price', 'a'), variant, reason: what);
    }
  });

  test('the exposure goes out again the next day', () async {
    var now = DateTime.now().millisecondsSinceEpoch;
    final c = await start(now: () => now);
    expect(await c.ready(_wait), isTrue);
    for (final hours in [0, 23, 2]) {
      now += Duration(hours: hours).inMilliseconds;
      c.flag('new-checkout', false);
    }
    expect(await c.flush(_wait), isTrue);
    expect([for (final e in net.items('/v1/events')) e['type']], ['exposure', 'exposure']);
  });

  test('without consent, the flags apply, and nothing stays on the device', () async {
    final c = await start(consent: FitaConsent.pending);
    expect(await c.ready(_wait), isTrue);
    expect(c.flag('new-checkout', false), isTrue);
    expect(File('${tmp.path}/flags').existsSync(), isFalse);
    unawaited(c.flush(_wait));
  });

  test('the exposure goes again when the variant changes, on the same day', () async {
    final c = await start();
    expect(await c.ready(_wait), isTrue);
    expect(c.variant('price', 'a'), 'b');
    expect(c.variant('price', 'a'), 'b');
    net.flagsBody = '{"flags":{"price":{"variant":"c","value":""}}}';
    c.identify('u1');
    expect(await c.ready(_wait), isTrue);
    c.variant('price', 'a');
    net.flagsBody = '{"flags":{"price":{"variant":"d","value":""}}}';
    c.identify('u1', company: 'Shop');
    expect(await c.ready(_wait), isTrue);
    expect(c.variant('price', 'a'), 'd');
    await c.flush(_wait);
    final seen = [
      for (final e in net.items('/v1/events'))
        if (e['type'] == 'exposure') e['variant'],
    ];
    expect(seen, ['b', 'c', 'd']);
  });

  test('the same user on another plan gets their flags again, without the ones saved before', () async {
    final c = await start();
    expect(await c.ready(_wait), isTrue);
    c.identify(7, properties: {'plan': 'free'});
    expect(await c.ready(_wait), isTrue);
    net.flagsDelay = const Duration(seconds: 1);
    net.flagsBody = '{"flags":{"new-checkout":{"variant":"off","value":"false"}}}';
    final asked = net.flagRequests.length;
    c.identify(7.0, properties: {'plan': 'free'});
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(net.flagRequests, hasLength(asked), reason: 'nothing changed');
    c.identify(
      7,
      properties: {
        'plan': 'pro',
        'seats': 3,
        'trial': false,
        'cart': [1],
      },
    );
    expect(await c.ready(const Duration(milliseconds: 50)), isFalse, reason: 'the ones of the free plan do not count');
    expect(await c.ready(_wait), isTrue);
    expect(c.flag('new-checkout', true), isFalse);
    expect((net.flagRequests.last['context']! as Map)['id'], '7');
    expect((net.flagRequests.last['context']! as Map)['properties'], {'plan': 'pro', 'seats': 3, 'trial': false});
  });
}
