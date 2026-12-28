// A Fita that receives and never answers, and one that is unreachable, over the real network: the app's launch and
// the calls do not wait for anything, and whoever asks to wait (ready, flush, close) returns in the time asked for.

import 'dart:io';
import 'dart:math';

import 'package:fita_sh/src/client.dart';
import 'package:fita_sh/src/options.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

void main() {
  late ServerSocket mute;
  final open = <Socket>[];
  var received = 0;

  setUp(() async {
    received = 0;
    mute = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    mute.listen((socket) {
      open.add(socket);
      socket.listen((data) => received += data.length, onError: (Object _) {});
    });
  });
  tearDown(() async {
    for (final socket in open) {
      socket.destroy();
    }
    open.clear();
    await mute.close();
  });

  Future<int> took(Future<void> Function() body) async {
    final watch = Stopwatch()..start();
    await body();
    return watch.elapsedMilliseconds;
  }

  void use(Client c) {
    for (var i = 0; i < 200; i++) {
      expect(c.flag('new-checkout', true), isTrue);
      expect(c.variant('price', 'a'), 'a');
      c.log('info', 'charging', {'i': i});
      c.track('purchased', {'i': i});
    }
    c.identify('u_1');
    c.screen('checkout');
    c.captureError(StateError('x'), StackTrace.current, null);
    c.uncaught(StateError('y'), StackTrace.current, 'PlatformDispatcher.onError');
  }

  // the first calls pay for Dart compiling them, which on a busy machine takes longer than what is measured here
  setUpAll(() async {
    final c = Client(device: FakeDevice(null), transport: FakeTransport()..flagsStatus = 404);
    await c.init('fita_br_pub_test1234567890', const FitaOptions(host: 'http://127.0.0.1:1'));
    use(c);
    await c.close(Duration.zero);
  });

  for (final down in [false, true]) {
    test('with Fita ${down ? 'unreachable' : 'mute'}, the app does not wait for anything', () async {
      final dir = Directory.systemTemp.createTempSync('fita-mute-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final c = Client(device: FakeDevice(dir));
      final host = 'http://127.0.0.1:${down ? 1 : mute.port}';
      final start = await took(
        () async => expect(await c.init('fita_br_pub_test1234567890', FitaOptions(host: host)), isTrue),
      );
      expect(start, lessThan(500), reason: 'the launch');
      // the best of three: nothing in them waits, and a busy machine may stop one for long
      final calls = [for (var i = 0; i < 3; i++) await took(() async => use(c))];
      expect(calls.reduce(min), lessThan(500), reason: 'the calls');
      expect(calls.reduce(max), lessThan(3000), reason: 'each time');
      expect(await took(() async => expect(await c.ready(const Duration(milliseconds: 300)), isFalse)), lessThan(800));
      expect(await took(() async => expect(await c.flush(const Duration(milliseconds: 300)), isFalse)), lessThan(800));
      expect(received, down ? 0 : greaterThan(0), reason: 'the mute one received the request');
      expect(await took(() async => expect(await c.close(const Duration(milliseconds: 300)), isFalse)), lessThan(800));
      // what did not go out stayed on the device
      expect(Directory('${dir.path}/errors').listSync().whereType<File>(), isNotEmpty);
    });
  }
}
