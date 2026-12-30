// The core's side of the session recording (contract/device_replay.json): which visit it is, what Fita wants, and the
// queue of the chunks. The pictures are of `fita_sh_replay`; here there is a fake one in its place.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fita_sh/bridge.dart';
import 'package:fita_sh/fita_sh.dart';
import 'package:fita_sh/src/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_time.dart';
import 'fakes.dart';
import 'traces_test.dart' show Phone, optionsWith, phoneTest, t0;

const on = '{"traces":{"sample_rate":0},"replay":{"enabled":true,"sample_rate":1,"on_error":0,"wifi_only":false}}';
const wifiOnly = '{"replay":{"enabled":true,"sample_rate":1,"on_error":0,"wifi_only":true}}';

class FakeRecording implements ReplayListener {
  final told = <String>[];
  Map<Object?, Object?> wanted = const {};
  String session = '';
  bool wifi = false;
  bool fails = false;
  void Function()? last;

  void _tell(String what) {
    told.add(what);
    if (fails) throw StateError('broken');
  }

  @override
  void visit(String? visitorId, String sessionId, int startedAt, Map<Object?, Object?> wanted) {
    this.wanted = wanted;
    session = sessionId;
    _tell(visitorId == null ? 'nobody' : 'visit $startedAt');
  }

  @override
  void screen(String path) => _tell('screen $path');

  @override
  void error(String message, String where) => _tell('error $message @ $where');

  @override
  Future<void> background() async => _tell('background');

  @override
  Future<void> closed() async {
    last?.call();
    _tell('closed');
  }

  @override
  Future<bool> isOnWifi() async => wifi;
}

List<int> chunk(int n) => gzip.encode(utf8.encode('{"seq":$n}'));

void main() {
  late FakeRecording it;
  setUp(() => it = FakeRecording());

  ReplayLink begin(Phone phone, {String? answer = on, FitaConsent consent = FitaConsent.granted}) {
    phone.net.settingsBody = answer;
    phone.open(optionsWith(consent: consent));
    final link = phone.client.onReplay(it)!;
    phone.time.elapse(const Duration(seconds: 1));
    return link;
  }

  List<Object?> sent(Phone phone) => [for (final s in phone.net.to('/v1/replay')) (s.json! as Map)['seq']];

  phoneTest('it is told of the visit, of the screen by its name in Fita and of what Fita wants', (phone) {
    final link = begin(phone);
    phone.client.screen('/order/123');
    expect(it.told, ['screen ', 'visit $t0', 'screen /order/:id']);
    expect(it.wanted['sample_rate'], 1);
    expect([link.env, link.os, link.personId, link.now], ['production', 'Android', '', t0 + 1001]);
    expect(phone.net.settingsAsked, hasLength(1)); // one question for the traces and the recording
    phone.client.identify('u_1');
    expect(link.personId, 'u_1');
  });

  phoneTest('a chunk goes as it is, in gzip, with the public key and a rest between two', (phone) {
    final link = begin(phone);
    link
      ..send(chunk(0))
      ..send(chunk(1));
    phone.time.elapse(const Duration(seconds: 1));
    expect(sent(phone), [0]);
    phone.time.elapse(const Duration(seconds: 3));
    expect(sent(phone), [0, 1]);
    final first = phone.net.to('/v1/replay').first;
    expect(first.headers['content-type'], 'application/json');
    expect(first.headers['authorization'], startsWith('Bearer fita_br_pub_'));
  });

  phoneTest('an error is told as it goes to Fita, with the place in the app', (phone) {
    begin(phone);
    phone.client.captureError(
      StateError('refused, password=hunter2'),
      StackTrace.fromString('#0      pay (package:shop/cart.dart:42:7)'),
      null,
    );
    phone.time.elapse(const Duration(milliseconds: 10));
    expect(it.told.last, startsWith('error StateError: '));
    expect(it.told.last, contains('cart.dart:42'));
    expect(it.told.last, isNot(contains('hunter2')));
  });

  phoneTest('turned off in Fita, or without an answer, nothing goes', (phone) {
    begin(phone, answer: '{"replay":{"enabled":false}}').send(chunk(0));
    phone.time.elapse(const Duration(minutes: 1));
    expect(sent(phone), isEmpty);
  });

  phoneTest('without consent nobody asks, and withdrawing it takes all away', (phone) {
    final link = begin(phone, consent: FitaConsent.pending);
    expect(
      [phone.net.settingsAsked.length, it.told],
      [
        0,
        ['screen '],
      ],
    );
    phone.consent(true);
    phone.time.elapse(const Duration(seconds: 1));
    expect(it.told.last, startsWith('visit '));
    phone.net.offline = true;
    link
      ..save({'seq': 1})
      ..send(chunk(0));
    phone.consent(false);
    expect([it.told.last, link.saved], ['nobody', isEmpty]);
    link
      ..save({'seq': 2})
      ..send(chunk(1));
    phone.net.offline = false;
    phone.time.elapse(const Duration(minutes: 2));
    expect([sent(phone), link.saved], [isEmpty, isEmpty]);
    phone.consent(true);
    phone.time.elapse(const Duration(seconds: 1));
    link.send(chunk(2));
    phone.time.elapse(const Duration(seconds: 1));
    expect(sent(phone), [2]);
  });

  group('the answers', () {
    for (final (name, answer, seqs, isOff) in [
      (
        'a chunk Fita does not take is thrown away',
        const SendResult(false, false, status: 400, code: 'body'),
        [0, 1],
        false,
      ),
      ('a wrong key stops it', const SendResult(false, false, status: 401), [0], true),
      ('turned off in Fita, too', const SendResult(false, false, status: 403, code: 'replay_off'), [0], true),
      (
        'and a screen that Fita does not record is only that chunk',
        const SendResult(false, false, status: 403, code: 'replay_page_off'),
        [0, 1],
        false,
      ),
    ]) {
      phoneTest(name, (phone) {
        final link = begin(phone);
        phone.net.results['/v1/replay'] = answer;
        link
          ..send(chunk(0))
          ..send(chunk(1));
        phone.time.elapse(const Duration(seconds: 30));
        expect(sent(phone), seqs);
        expect(it.told.last == 'nobody', isOff);
      });
    }

    phoneTest('with no connection it waits, in order', (phone) {
      final link = begin(phone);
      phone.net.offline = true;
      link
        ..send(chunk(0))
        ..send(chunk(1));
      phone.time.elapse(const Duration(seconds: 5));
      phone.net.offline = false;
      phone.time.elapse(const Duration(minutes: 3));
      expect(sent(phone), [0, 1]);
    });
  });

  phoneTest('only on Wi-Fi, it waits for it', (phone) {
    begin(phone, answer: wifiOnly).send(chunk(0));
    phone.time.elapse(const Duration(minutes: 3));
    expect(sent(phone), isEmpty);
    it.wifi = true;
    phone.time.elapse(const Duration(minutes: 3));
    expect(sent(phone), [0]);
  });

  phoneTest('the app that leaves, comes back and closes says so', (phone) {
    final link = begin(phone);
    unawaited(phone.client.background());
    phone.time.elapse(const Duration(seconds: 1));
    expect(it.told.last, 'background');
    phone.client.foreground();
    phone.time.elapse(const Duration(seconds: 1));
    expect(it.told.last, startsWith('visit'));
    it.last = () => link.send(chunk(9));
    unawaited(phone.client.close(const Duration(seconds: 2)));
    phone.time.elapse(const Duration(seconds: 6));
    expect(it.told.last, 'closed');
    expect(sent(phone), [9]);
    link.send(chunk(10)); // past the end
    phone.time.elapse(const Duration(minutes: 1));
    expect(sent(phone), [9]);
  });

  phoneTest('a recording that breaks never reaches the app', (phone) {
    it.fails = true;
    begin(phone);
    phone.client.screen('/cart');
    unawaited(phone.client.background());
    phone.time.elapse(const Duration(seconds: 1));
    expect(phone.device.printedText, contains('the session recording failed'));
  });

  phoneTest('in development there is no one to send to, and only one can record', (phone) {
    phone.open(optionsWith(env: 'development'));
    expect(phone.client.onReplay(it), isNull);
    begin(phone);
    expect(phone.client.onReplay(FakeRecording()), isNull);
  });

  test('what was kept is there when the app opens again', () async {
    final dir = await Directory.systemTemp.createTemp('fita-replay');
    addTearDown(() => dir.delete(recursive: true));
    Future<ReplayLink> open() async {
      final phone = Phone(FakeTime(), dir: dir)..net.settingsBody = on;
      await phone.client.init('fita_br_pub_test1234567890', optionsWith());
      final link = phone.client.onReplay(it)!;
      await eventually(() => it.told.any((t) => t.startsWith('visit')));
      return link;
    }

    (await open()).save({'session': 's', 'seq': 4});
    await Future<void>.delayed(const Duration(milliseconds: 200));
    it = FakeRecording();
    expect((await open()).saved['seq'], 4);
  });
}
