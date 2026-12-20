// What separates a defect in the SDK from the customer's app.

import 'package:fita_sh/src/guard.dart';
import 'package:fita_sh/src/keys.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

void main() {
  late FakeDevice device;
  late Guard guard;
  var now = 1000000;

  setUp(() {
    device = FakeDevice(null);
    guard = Guard(device, () => now);
  });

  test('an internal error becomes the fallback and a warning with only the type, once a minute per topic', () {
    int broken(String name) => guard.call(name, 7, () => throw StateError('senha=must-not-leak'));
    expect([broken('track'), broken('track'), broken('log')], [7, 7, 7]);
    expect(device.printed, [
      '[fita] internal error in track, the app carries on: StateError',
      '[fita] internal error in log, the app carries on: StateError',
    ]);
    now += 59999;
    broken('track');
    expect(device.printed, hasLength(2));
    now += 1;
    broken('track');
    expect(device.printed, hasLength(3));
  });

  test('from inside another SDK call, it does not even run; after an error, it runs again', () {
    expect(guard.call('outer', 'fallback', () => guard.call('inner', 'fallback', () => 'ran')), 'fallback');
    guard.call<void>('broken', null, () => throw StateError('x'));
    expect(guard.call('after', 'fallback', () => 'ran'), 'ran');
  });

  test('an error after the await does not get out either', () async {
    Future<bool> late() async {
      await Future<void>.delayed(Duration.zero);
      throw StateError('senha=must-not-leak');
    }

    expect(await guard.later('flush', false, late), isFalse);
    expect(device.printed, ['[fita] internal error in flush, the app carries on: StateError']);
  });

  test('the key does not show up when someone writes its object', () {
    expect('${parseKey('fita_br_pub_test1234567890')}', 'Key(br, public)');
    expect('${parseKey('fita_br_xxx_test1234567890')}', isNot(contains('test1234567890')));
  });
}
