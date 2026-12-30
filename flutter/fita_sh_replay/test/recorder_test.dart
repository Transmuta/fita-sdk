// A visit being recorded, against contract/device_replay.json: what Fita asks for, what the events look like, where a
// chunk ends, and what never goes.

import 'dart:convert';

import 'package:fita_sh_replay/src/events.dart';
import 'package:fita_sh_replay/src/recorder.dart';
import 'package:fita_sh_replay/src/wanted.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

final a = pictureOf('AAAA');
final b = pictureOf('BBBB');
final big = Picture(base64Decode('A' * 180000));

Map<String, Object?> wanted(double sample, double onError) => {
  'enabled': true,
  'sample_rate': sample,
  'on_error': onError,
};

void main() {
  late FakeLink link;
  late List<Map<String, Object?>> sent;
  late List<int> alarms;
  late Recorder recorder;

  Recorder newRecorder() =>
      Recorder(link, send: sent.add, alarm: alarms.add, ignored: patternsOf(['/pin', '/account/*']));

  setUp(() {
    link = FakeLink();
    sent = [];
    alarms = [];
    recorder = newRecorder();
  });

  void begin(double sample, double onError) =>
      recorder.visit('device0001', 'visit0001', t0, wanted(sample, onError), 0.5);
  void frame(Picture picture, int at) => recorder.frame(picture, 360, 780, at);
  void touch(int x, int y, int at) => recorder.touch(x, y, 360, 780, at);
  List<String> paths() => [for (final c in sent) '${c['seq']} ${c['view']} ${c['path']}'];

  group('the contract', () {
    final c = contract();
    if (c == null) return;
    final images = c['images']! as Map;
    Picture image(String name) => Picture(base64Decode((images[name] as String).split(',').last));
    // the examples only say the name of the picture
    String filled(Object? example) =>
        jsonEncode(example).replaceAllMapped(RegExp(r'\{\{(\w+)\}\}'), (m) => images[m[1]] as String);

    test('settings', () {
      var cases = 0;
      for (final each in listOf((c['settings']! as Map)['cases'])) {
        if ((each['code']! as Map).isNotEmpty) continue; // off in the code: FitaReplay does not even begin
        cases++;
        sent.clear();
        link.saved = const {};
        final replay = each['replay'] as Map? ?? const {};
        final expected = each['expected'] as Map?;
        final r = newRecorder()
          ..visit(each['consent'] == true ? 'device0001' : null, 'visit0001', t0, replay, 0)
          ..screen('/home', t0);
        expect(r.isOn(t0), expected != null, reason: '${each['name']}');
        if (expected == null) {
          r
            ..frame(a, 360, 780, t0)
            ..error('e', '', t0);
          expect([sent.length, r.waiting], [0, 0], reason: '${each['name']}');
        } else {
          final read = Wanted.read(replay)!;
          expect([read.sampleRate, read.onError], [expected['sample_rate'], expected['on_error']]);
        }
      }
      expect(cases, 5);
    });

    test('screens', () {
      for (final each in listOf((c['screens']! as Map)['cases'])) {
        final read = Wanted.read({
          ...wanted(1, 0),
          'screens': each['screens'],
          'ignore_screens': each['ignore_screens'],
        });
        expect(read!.has(each['screen']! as String), each['recorded'], reason: '$each');
      }
    });

    test('the first two chunks, byte by byte', () {
      begin(1, 0);
      recorder.screen('/order/:id', t0);
      frame(image('webp_a'), t0);
      frame(image('webp_b'), t0 + 1000);
      touch(180, 390, t0 + 1500);
      frame(image('webp_a'), t0 + 11000);
      recorder.error('IllegalStateException: cart is empty', 'CartViewModel.kt:42', t0 + 12500);
      final examples = listOf((c['chunks']! as Map)['examples']);
      expect(sent, hasLength(2));
      for (var i = 0; i < 2; i++) {
        expect(jsonEncode(sent[i]), filled(examples[i]['body']));
      }
    });

    test('events', () {
      final events = c['events']! as Map<String, Object?>;
      final mine = {
        'size': sizeEvent(t0, 360, 780),
        'snapshot': snapshotEvent(t0 + 1, image('webp_a')),
        'frame': frameEvent(t0 + 1000, image('webp_b')),
        'screen': screenEvent(t0 + 2, '/order/:id'),
        'touch': touchEvent(t0 + 1500, 180, 390, 360, 780, 1),
        'repeated_touch': touchEvent(t0 + 1900, 180, 390, 360, 780, 4),
        'error': errorEvent(t0 + 2500, 'IllegalStateException: cart is empty', 'CartViewModel.kt:42'),
      };
      expect(mine.keys.toSet(), events.keys.toSet());
      for (final name in events.keys) {
        expect(jsonEncode(mine[name]), filled(events[name]), reason: name);
      }
    });
  });

  test('a JPEG says so', () {
    expect(pictureOf('/9j/').toJson(), 'data:image/jpeg;base64,/9j/');
  });

  test('each screen is a view, with a page of its own', () {
    begin(1, 0);
    recorder.screen('/home', t0);
    frame(a, t0);
    recorder
      ..screen('/home', t0 + 100) // the same one
      ..screen('', t0 + 200)
      ..screen('/cart', t0 + 2000);
    frame(a, t0 + 2100);
    recorder.close();
    expect(paths(), ['0 0 /home', '1 1 /cart']);
    expect([for (final c in sent) kindsOf(c)], everyElement(['size', 'page', 'nav']));
  });

  test('the screen and the touches may come before the picture', () {
    recorder.screen('/home', t0);
    begin(1, 0);
    touch(10, 10, t0 + 50);
    for (var i = 0; i < 40; i++) {
      touch(200, i * 100, t0 + 60);
    }
    frame(a, t0 + 100);
    recorder.close();
    final at = [for (final e in eventsOf(sent.single)) e['timestamp']! as int];
    expect(at, hasLength(3 + 20));
    expect(at, [...at]..sort());
  });

  test('a chunk closes by time, by size and by how many pictures', () {
    begin(1, 0);
    recorder.screen('/home', t0);
    frame(a, t0);
    recorder.tick(t0 + 4000);
    expect(
      [alarms, sent.length],
      [
        [10000, 6000],
        0,
      ],
    );
    recorder.tick(t0 + 10000);
    expect(sent, hasLength(1));
    recorder.tick(t0 + 20000); // nothing open: a screen that stands still makes no chunk
    expect(sent, hasLength(1));
    frame(big, t0 + 21000);
    expect(sent, hasLength(2));
    for (var i = 0; i < 60; i++) {
      frame(a, t0 + 22000 + i);
    }
    expect(sent, hasLength(3));
    expect(eventsOf(sent[2]), hasLength(60));
  });

  test('a device that turned has a new page, in a new chunk', () {
    begin(1, 0);
    recorder.screen('/home', t0);
    frame(a, t0);
    recorder
      ..frame(b, 780, 360, t0 + 1000)
      ..close();
    expect(kindsOf(sent[1]), ['size', 'page']);
    expect(sent[1]['view'], 0);
  });

  test('the third touch in the same place within a second is rage', () {
    begin(1, 0);
    recorder.screen('/home', t0);
    frame(a, t0);
    touch(100, 100, t0 + 100);
    touch(110, 110, t0 + 300);
    touch(300, 700, t0 + 400); // elsewhere
    touch(100, 105, t0 + 500);
    touch(100, 100, t0 + 3000);
    touch(100, 100, t0 + 3900);
    touch(100, 100, t0 + 4800); // never three within a second
    recorder.close();
    expect(kindsOf(sent.single).skip(3), ['click', 'click', 'click', 'rage', 'click', 'click', 'click']);
  });

  test('a screen that is never recorded leaves nothing, nor what was near it, and counts as a view', () {
    begin(1, 1);
    recorder.screen('/home', t0);
    frame(a, t0);
    frame(b, t0 + 5000);
    touch(1, 1, t0 + 5100);
    recorder.screen('/pin', t0 + 5500); // the last picture may already be of it
    expect(kindsOf(sent.single), ['size', 'page', 'nav']);
    expect(recorder.isOn(t0 + 6000), isFalse);
    frame(b, t0 + 6000);
    touch(5, 5, t0 + 6000);
    recorder
      ..error('e', '', t0 + 6100)
      ..screen('/account/card', t0 + 7000)
      ..screen('/done', t0 + 9000);
    expect(recorder.isOn(t0 + 9500), isFalse); // still near the other one
    frame(b, t0 + 9500);
    frame(b, t0 + 10100);
    recorder.close();
    expect(paths(), ['0 0 /home', '1 3 /done']);
  });

  test('a screen that only flashed before one that is never recorded leaves nothing', () {
    begin(1, 0);
    recorder.screen('/home', t0);
    frame(a, t0);
    recorder.screen('/pin', t0 + 300);
    expect(sent, isEmpty);
  });

  test('what was not drawn keeps the last minute, and nothing leaves until an error', () {
    begin(0, 1);
    recorder.screen('/home', t0);
    for (var i = 0; i < 120; i++) {
      frame(i.isEven ? a : b, t0 + i * 1000);
    }
    expect(sent, isEmpty);
    expect(recorder.waiting, lessThanOrEqualTo(8));
    recorder.error('boom', 'cart.dart:7', t0 + 120500);
    expect(sent.length, greaterThanOrEqualTo(6));
    expect(eventsOf(sent.first).first['timestamp'], greaterThanOrEqualTo(t0 + 50000));
    expect(kindsOf(sent.first).take(3), ['size', 'page', 'nav']);
    expect(kindsOf(sent.last).last, 'error');
    expect([for (final c in sent) c['seq']], [for (var i = 0; i < sent.length; i++) i]);
    final before = sent.length;
    frame(a, t0 + 121000); // from here on it goes as it happens
    recorder.close();
    expect(sent, hasLength(before + 1));
  });

  test('what waits also has a limit of memory', () {
    begin(0, 1);
    recorder.screen('/home', t0);
    for (var i = 0; i < 30; i++) {
      frame(big, t0 + i * 1000);
    }
    expect(recorder.waiting, lessThanOrEqualTo(4));
  });

  test('the draw is once per visit, and also holds when the app opens again in it', () {
    recorder
      ..visit('device0001', 'visit0001', t0, wanted(0.4, 0), 0.5)
      ..screen('/home', t0);
    expect(recorder.isOn(t0), isFalse);
    recorder.visit('device0001', 'visit0001', t0, wanted(1, 1), 0); // a change is for the next visit
    expect(recorder.isOn(t0), isFalse);
    recorder.visit('device0001', 'visit0002', t0, wanted(1, 1), 0);
    expect(recorder.isOn(t0), isTrue);
    frame(a, t0);
    recorder.close();

    final again = newRecorder()
      ..visit('device0001', 'visit0002', t0, wanted(0.1, 0), 0.99)
      ..screen('/cart', t0 + 60000);
    expect(again.isOn(t0 + 60000), isTrue);
    again
      ..frame(a, 360, 780, t0 + 60000)
      ..close();
    expect(paths(), ['0 0 /home', '1 1 /cart']);
  });

  test('on_error is drawn among the ones that were not', () {
    recorder
      ..visit('device0001', 'visit0001', t0, wanted(0.5, 0.5), 0.8) // 0.6 of the other half
      ..screen('/home', t0);
    expect(recorder.isOn(t0), isFalse);
    recorder.visit('device0001', 'visit0002', t0, wanted(0.5, 0.5), 0.7); // 0.4 of it
    expect(recorder.isOn(t0), isTrue);
  });

  test('without consent nothing stays', () {
    begin(0, 1);
    recorder.screen('/home', t0);
    frame(a, t0);
    recorder.close();
    expect(recorder.waiting, 1);
    recorder.visit(null, '', 0, const {}, 0);
    expect(recorder.waiting, 0);
    recorder
      ..error('e', '', t0 + 1)
      ..close();
    expect([sent.length, recorder.isOn(t0)], [0, false]);
  });

  test('it stops at an hour, at too many chunks and when told to', () {
    begin(1, 0);
    recorder.screen('/home', t0);
    for (var i = 0; i < 50; i++) {
      frame(a, t0 + i * 100);
      recorder.close();
    }
    expect(sent, hasLength(28)); // in one minute
    frame(b, t0 + 70000);
    recorder.close();
    expect(kindsOf(sent[28]), ['size', 'page', 'nav']); // the page may have been lost
    expect(recorder.isOn(t0 + 3600000), isFalse);
    recorder.stop();
    expect(recorder.isOn(t0 + 5000), isFalse);
    expect(link.saved['mode'], 'none');

    link.saved = {'session': 'visit0002', 'seq': 2000, 'view': 3, 'mode': 'all'};
    recorder.visit('device0001', 'visit0002', t0, wanted(1, 0), 0);
    expect(recorder.isOn(t0), isFalse);
    link.saved = {'session': 'visit0003', 'seq': 'x', 'view': null, 'mode': 'other'};
    recorder.visit('device0001', 'visit0003', t0, wanted(1, 0), 0);
    expect(recorder.isOn(t0), isFalse);
  });

  test('what cannot be read is off', () {
    expect(Wanted.read(wanted(double.nan, 7)), isNull);
    expect(Wanted.read({'enabled': 'yes', 'sample_rate': 1}), isNull);
    expect(Wanted.read({'enabled': true, 'sample_rate': '1'}), isNull);
    expect(patternsOf([1, ' ', null]), isEmpty);
    expect(patternsOf('/pin'), isEmpty);
  });
}
