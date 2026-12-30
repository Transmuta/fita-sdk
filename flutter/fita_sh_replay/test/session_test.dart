// The recording as a whole, on a screen of Flutter's: when a picture is taken and when it is not, the touches, and what
// goes to the SDK. The device is fake; the chunks are packed for real, in their isolate.

// ignore_for_file: deprecated_member_use (Material in Flutter itself: the package that replaces it is too new)

import 'dart:async';

import 'package:fita_sh_replay/fita_sh_replay.dart';
import 'package:fita_sh_replay/src/screen_device.dart';
import 'package:fita_sh_replay/src/session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

const wanted = {'enabled': true, 'sample_rate': 1, 'on_error': 0};

Widget app(String text, [Color colour = Colors.white]) => MaterialApp(
  home: Scaffold(
    backgroundColor: colour,
    body: Center(child: Text(text)),
  ),
);

void main() {
  late FakeLink link;
  late FakeScreen device;
  late Session session;

  /// Time goes by for the timers and for the clock of the recording, which is a real one.
  Future<void> wait(WidgetTester tester, int ms) async {
    link.time += ms;
    await tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
    await tester.pump(Duration(milliseconds: ms));
    await tester.pump(const Duration(milliseconds: 1));
  }

  Future<void> begin(WidgetTester tester, {Widget? home, Map<String, Object?> replay = wanted}) async {
    link = FakeLink();
    device = FakeScreen();
    session = Session(device);
    await tester.pumpWidget(home ?? app('12'));
    session
      ..start(link, ['/pin'])
      ..visit('device0001', 'visit0001', t0, replay)
      ..screen('/home');
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 1));
  }

  /// Part of it is in the time of the test, and part in that of the isolate which packs a chunk.
  Future<void> finish(WidgetTester tester, Future<void> what) async {
    var isDone = false;
    unawaited(what.whenComplete(() => isDone = true));
    for (var i = 0; i < 200 && !isDone; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(isDone, isTrue);
  }

  Future<void> end(WidgetTester tester) async {
    await finish(tester, session.closed());
    await tester.pump(const Duration(seconds: 20)); // the timers that were on
  }

  testWidgets('a screen that stands still is drawn once, and a change, at the next turn', (tester) async {
    await begin(tester);
    expect(device.drawn, hasLength(1));
    expect(device.drawn.single.always, isTrue);
    for (var i = 0; i < 3; i++) {
      await wait(tester, 400);
    }
    expect(device.drawn, hasLength(1));
    await tester.pumpWidget(app('12', Colors.black));
    await wait(tester, 1100);
    expect(device.drawn, hasLength(2));
    await tester.pumpWidget(app('12', Colors.red)); // too soon for another
    await tester.pump(const Duration(milliseconds: 200));
    expect(device.drawn, hasLength(2));
    await end(tester);
    expect(kindsOf(link.sent.single), ['size', 'page', 'nav', 'frame']);
    expect(link.sent.single['path'], '/home');
    expect(eventsOf(link.sent.single).first['data'], {'href': 'about:blank', 'width': 800, 'height': 600});
  });

  testWidgets('another screen makes the picture on its way be of no use', (tester) async {
    await begin(tester);
    device.holds = Completer();
    await tester.pumpWidget(app('12', Colors.black));
    await wait(tester, 1100);
    expect(device.drawn, hasLength(2));
    session.screen('/cart');
    device.holds!.complete();
    device.holds = null;
    await wait(tester, 1100);
    await end(tester);
    expect(
      [for (final c in link.sent) '${c['path']} ${kindsOf(c).join(' ')}'],
      ['/home size page nav', '/cart size page nav'],
    );
  });

  testWidgets('a touch goes with its place, and not when it moves, when it is long gone or on a protected window', (
    tester,
  ) async {
    await begin(tester);
    await tester.tapAt(const Offset(30, 40));
    await tester.pump();
    await tester.dragFrom(const Offset(30, 40), const Offset(0, 200));
    await tester.pump();
    device.secret = true;
    await tester.tapAt(const Offset(50, 60));
    await tester.pump();
    device.secret = false;
    link.time += 2000; // what is near a screen that is never recorded does not go
    session.screen('/pin');
    await tester.tapAt(const Offset(70, 80));
    await tester.pump();
    await end(tester);
    final touches = [
      for (final c in link.sent)
        for (final e in eventsOf(c))
          if (((e['data']! as Map)['payload'] as Map?)?['kind'] == 'click') (e['data']! as Map)['payload'],
    ];
    expect(touches, [
      {'kind': 'click', 'x': 30, 'y': 40, 'pw': 800, 'ph': 600, 'vw': 800, 'vh': 600},
    ]);
  });

  testWidgets('two fingers, or one that the system took, are no touch', (tester) async {
    await begin(tester);
    final one = await tester.startGesture(const Offset(30, 40), pointer: 7);
    final two = await tester.startGesture(const Offset(300, 40), pointer: 8);
    await one.up();
    await two.up();
    final three = await tester.startGesture(const Offset(30, 40), pointer: 9);
    await three.cancel();
    await tester.pump();
    await end(tester);
    expect(kindsOf(link.sent.single), isNot(contains('click')));
  });

  testWidgets('out of the front there are no pictures, and on the way back there are', (tester) async {
    await begin(tester);
    await finish(tester, session.background());
    expect(link.sent, hasLength(1));
    await tester.pumpWidget(app('12', Colors.black));
    await wait(tester, 1100);
    expect(device.drawn, hasLength(1));
    session.visit('device0001', 'visit0001', t0, wanted);
    await wait(tester, 1100);
    expect(device.drawn, hasLength(2));
    await end(tester);
  });

  testWidgets('without consent, not even what was on its way to the queue goes', (tester) async {
    await begin(tester);
    session
      ..error('boom', 'cart.dart:7')
      ..visit(null, 'visit0001', t0, const {});
    await wait(tester, 1100);
    await tester.pumpWidget(app('12', Colors.black));
    await wait(tester, 1100);
    await end(tester);
    expect([link.sent.length, device.drawn.length], [0, 1]);
  });

  testWidgets('what Fita does not want is not even looked at', (tester) async {
    await begin(tester, replay: const {'enabled': false});
    await wait(tester, 1100);
    await end(tester);
    expect([link.sent.length, device.drawn.length], [0, 0]);
  });

  testWidgets('a device that is hot rests, and one that cannot take it stops', (tester) async {
    await begin(tester);
    device.answer = Drawn(picture: pictureOf('BBBB'), isHot: true);
    await tester.pumpWidget(app('12', Colors.black));
    await wait(tester, 1100);
    expect(device.drawn, hasLength(2));
    device.answer = Drawn(picture: pictureOf('BBBB'), workMs: 9000);
    await tester.pumpWidget(app('12', Colors.red));
    await wait(tester, 1100);
    expect(device.drawn, hasLength(2)); // hot
    await end(tester);

    await begin(tester);
    device.answer = Drawn(picture: pictureOf('BBBB'), workMs: 90000);
    for (var i = 0; i < 6; i++) {
      session.screen('/s$i');
      await tester.pumpWidget(app('12', Color(0xff000000 + i)));
      await wait(tester, 6100);
    }
    expect(link.warned, ['weight']);
    final before = device.drawn.length;
    await tester.pumpWidget(app('12', Colors.teal));
    await wait(tester, 6100);
    expect(device.drawn, hasLength(before));
    await end(tester);
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('on iOS all that is spent counts, and the next picture waits until it is paid', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await begin(tester);
    debugDefaultTargetPlatformOverride = null; // only the start asks for it
    expect(device.drawn, hasLength(1));
    // 300 ms of work are more than 6 s of a budget of 40 ms in each second, and 6 s are the most that it waits
    device.answer = Drawn(picture: pictureOf('BBBB'), workMs: 300);
    await tester.pumpWidget(app('12', Colors.black));
    await wait(tester, 6100);
    expect(device.drawn, hasLength(2));
    await tester.pumpWidget(app('12', Colors.red));
    await wait(tester, 3000);
    expect(device.drawn, hasLength(2));
    await wait(tester, 3200);
    expect(device.drawn, hasLength(3));
    await end(tester);
  });

  testWidgets('a drawing that fails is lost, and only that', (tester) async {
    await begin(tester);
    device.fails = true;
    await tester.pumpWidget(app('12', Colors.black));
    await wait(tester, 1100);
    device.fails = false;
    await wait(tester, 1100);
    await end(tester);
    expect(tester.takeException(), isNull);
    expect(kindsOf(link.sent.single), ['size', 'page', 'nav', 'frame']);
  });

  testWidgets('the pixels of a piece that shows go to the drawing', (tester) async {
    await begin(
      tester,
      home: const MaterialApp(
        home: Center(
          child: FitaShow(
            child: ColoredBox(color: Color(0xff2563eb), child: SizedBox(width: 90, height: 40)),
          ),
        ),
      ),
    );
    await wait(tester, 300);
    final piece = device.drawn.single.pieces.single;
    // the test's screen has 3 pixels for each point, and the picture, at most 480 of width
    expect([piece.width, piece.height], [54, 24]);
    expect(piece.pixels.take(4), [0x25, 0x63, 0xeb, 0xff]);
    await end(tester);
  });

  group('the plugin', () {
    const channel = MethodChannel('sh.fita/flutter_replay');
    void answer(Future<Object?> Function(MethodCall call) how) =>
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, how);

    testWidgets('draws, and says how the device is', (tester) async {
      final calls = <MethodCall>[];
      answer((call) async {
        calls.add(call);
        return switch (call.method) {
          'draw' => {
            'picture': Uint8List.fromList([82, 73]),
            'calm': true,
            'hot': false,
            'ms': 12.0,
          },
          _ => false,
        };
      });
      const screen = ChannelScreen();
      final drawn = await screen.draw(2, 3, Int32List(6), [
        (index: 0, width: 1, height: 1, pixels: Uint8List(4)),
      ], always: true);
      expect([drawn.picture!.bytes.length, drawn.isCalm, drawn.isHot, drawn.workMs], [2, true, false, 12.0]);
      expect((calls.single.arguments as Map).keys, ['width', 'height', 'blocks', 'always', 'pieces']);
      expect([await screen.isSecret(), await screen.isOnWifi()], [false, false]);
    });

    testWidgets('when it does not answer, the window is protected and there is no Wi-Fi', (tester) async {
      answer((call) async => throw PlatformException(code: 'fita'));
      const screen = ChannelScreen();
      expect([await screen.isSecret(), await screen.isOnWifi()], [true, false]);
    });

    testWidgets('it only turns on on a phone, after Fita, and off is until the app opens again', (tester) async {
      FitaReplay.debugReset();
      FitaReplay.ignoreScreens(['/pin']);
      expect(FitaReplay.install(), isFalse); // Fita did not start
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      expect(FitaReplay.install(), isFalse);
      debugDefaultTargetPlatformOverride = null;
      FitaReplay.off();
      expect(FitaReplay.install(), isFalse);
      FitaReplay.debugReset();
    });
  });
}
