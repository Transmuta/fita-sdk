// The bridge to the native part, through the real channel, with a fake platform on the other side.

import 'dart:async';
import 'dart:io';

import 'package:fita_sh/src/channel_device.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('sh.fita/flutter');
  final device = ChannelDevice();
  final calls = <MethodCall>[];

  void platform(Object? Function(MethodCall call)? answer) {
    messenger.setMockMethodCallHandler(
      channel,
      answer == null
          ? null
          : (call) async {
              calls.add(call);
              return answer(call);
            },
    );
  }

  setUp(calls.clear);
  tearDown(() => platform(null));

  test('what Android says becomes the folder, the version and the error context', () async {
    platform(
      (_) => {
        'dir': '/data/app/no_backup/fita-flutter',
        'os': 'Android',
        'osVersion': '16',
        'apiLevel': 36,
        'family': 'Android',
        'manufacturer': 'Google',
        'brand': '',
        'model': 'Pixel 6',
        'arch': 'arm64-v8a',
        'appId': 'com.shop.app',
        'appVersion': '2.14.1',
        'appBuild': '88',
        'processStart': 1797000000000,
      },
    );
    final info = await device.info();
    expect(
      (info.dir, info.appId, info.appVersion, info.appBuild, info.processStart),
      ('/data/app/no_backup/fita-flutter', 'com.shop.app', '2.14.1', '88', 1797000000000),
    );
    expect(info.contexts, {
      'os': {'name': 'Android', 'version': '16', 'api_level': 36},
      'device': {'family': 'Android', 'manufacturer': 'Google', 'model': 'Pixel 6', 'arch': 'arm64-v8a'},
      'app': {'app_identifier': 'com.shop.app', 'app_version': '2.14.1', 'app_build': '88'},
      'runtime': {'name': 'dart', 'version': Platform.version.split(' ').first},
    });
  });

  test('without the native part, or with it broken, nothing throws', () async {
    for (final answer in <Object? Function(MethodCall)?>[null, (_) => throw PlatformException(code: 'x')]) {
      platform(answer);
      final info = await device.info();
      expect(info.dir, isNull);
      expect(info.contexts['os'], {'name': Platform.operatingSystem});
      await device.startNative(const {'key': 'fita_br_pub_test1234567890'});
      device.scope('u_1', const {}, null);
      expect(await device.closeNative(const Duration(seconds: 1)), isTrue);
    }
  });

  test('start, the scope and close reach the native part the way it reads them', () async {
    platform((call) => call.method == 'close' ? false : null);
    await device.startNative(const {'key': 'fita_br_pub_test1234567890', 'crashes': true});
    device.scope('u_1', const {'price': 'b'}, '/checkout');
    expect(await device.closeNative(const Duration(milliseconds: 1500)), isFalse);
    expect(
      {for (final c in calls) c.method: c.arguments},
      {
        'start': {'key': 'fita_br_pub_test1234567890', 'crashes': true},
        'scope': {
          'userId': 'u_1',
          'flags': {'price': 'b'},
          'screen': '/checkout',
        },
        'close': {'timeoutMs': 1500},
      },
    );
  });

  test('the starts, the first frame and the way out, as the native part says them', () async {
    platform(
      (call) => switch (call.method) {
        'info' => {'os': 'iOS', 'systemName': 'iPadOS'},
        'nextStart' => {'cold': true, 'at': 1798459200000, 'ms': 812},
        'online' => false,
        _ => null,
      },
    );
    expect((await device.info()).os, 'iPadOS');
    expect(await device.nextStart(), (cold: true, at: 1798459200000, took: const Duration(milliseconds: 812)));
    expect(await device.isOnline(), isFalse);
    device
      ..drawn(const Duration(milliseconds: 7))
      ..drawn(null);
    expect(
      [for (final c in calls.skip(3)) c.arguments],
      [
        {'agoMs': 7},
        {'agoMs': null},
      ],
    );
  });

  test('a native part without them, broken, or with an answer that says nothing', () async {
    for (final answer in <Object? Function(MethodCall)?>[
      null,
      (_) => throw PlatformException(code: 'x'),
      (_) => null,
    ]) {
      platform(answer);
      expect([await device.nextStart(), await device.isOnline()], [null, null]);
      device.drawn(Duration.zero);
    }
    platform((_) => {'cold': 'yes', 'at': 1, 'ms': 1});
    expect(await device.nextStart(), isNull);
    platform((_) => {'cold': true, 'at': 1, 'ms': -1});
    expect(await device.nextStart(), isNull);
    platform((_) => <String, Object?>{});
    expect((await device.info()).os, isNull);
  });

  test('the warning goes to the console outside the app\'s zone, and does not come back as a log', () {
    final seen = <String>[];
    runZoned(
      () => device.print('[fita] warning'),
      zoneSpecification: ZoneSpecification(print: (_, _, _, line) => seen.add(line)),
    );
    expect(seen, isEmpty);
  });
}
