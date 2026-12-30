// The Flutter hooks: the error nobody handled (chained to what was already there), print, the Navigator's screens
// and the app's life cycle.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:fita_sh/fita_sh.dart';
import 'package:fita_sh/src/client.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

const key = 'fita_br_pub_test1234567890';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late FakeTransport net;
  late FakeDevice device;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('fita-hooks-');
    net = FakeTransport();
    device = FakeDevice(Directory('${tmp.path}/fita'));
    Fita.debugClient = () => Client(device: device, transport: net);
  });

  tearDown(() async {
    await Fita.close(Duration.zero);
    Fita.debugReset();
    await deleteFolder(tmp);
  });

  test('the error nobody handled goes out, and whoever was already there still decides', () async {
    final seenByApp = <Object>[];
    final flutterBefore = FlutterError.onError;
    FlutterError.onError = (details) => seenByApp.add(details.exception);
    final dispatcher = PlatformDispatcher.instance;
    final platformBefore = dispatcher.onError;
    dispatcher.onError = (error, stack) {
      seenByApp.add(error);
      return true;
    };
    try {
      await Fita.init(
        key: key,
        options: const FitaOptions(host: 'http://127.0.0.1:9'),
      );
      FlutterError.reportError(FlutterErrorDetails(exception: StateError('in the build'), stack: StackTrace.current));
      FlutterError.reportError(FlutterErrorDetails(exception: StateError('silent'), silent: true));
      expect(dispatcher.onError!(StateError('unhandled crash'), StackTrace.current), isTrue);
      expect(await Fita.flush(), isTrue);
      final messages = [for (final e in net.errors) (((e['exception']! as Map)['values'] as List).last as Map)];
      // each error is a request, and they go out together: the order of arrival is not a promise
      expect(
        {for (final m in messages) m['value']: (m['mechanism']! as Map)['type']},
        {'in the build': 'FlutterError', 'unhandled crash': 'PlatformDispatcher.onError'},
      );
      expect([for (final m in messages) (m['mechanism']! as Map)['handled']], [false, false]);
      expect(seenByApp.length, 3, reason: 'whoever was already there receives all of them, even the silent one');
      await Fita.close();
      FlutterError.reportError(FlutterErrorDetails(exception: StateError('after')));
      expect(seenByApp.length, 4, reason: 'close puts the previous hook back');
    } finally {
      FlutterError.onError = flutterBefore;
      dispatcher.onError = platformBefore;
    }
  });

  test('with nobody before, PlatformDispatcher.onError returns false, as without the SDK', () async {
    final dispatcher = PlatformDispatcher.instance;
    final platformBefore = dispatcher.onError;
    dispatcher.onError = null;
    try {
      await Fita.init(
        key: key,
        options: const FitaOptions(host: 'http://127.0.0.1:9'),
      );
      expect(dispatcher.onError!(StateError('x'), StackTrace.empty), isFalse);
    } finally {
      dispatcher.onError = platformBefore;
    }
  });

  test('with nobody before, Flutter shows the error as it would', () async {
    final flutterBefore = FlutterError.onError;
    final presentBefore = FlutterError.presentError;
    final shown = <Object>[];
    FlutterError.onError = null;
    FlutterError.presentError = (details) => shown.add(details.exception);
    try {
      await Fita.init(
        key: key,
        options: const FitaOptions(host: 'http://127.0.0.1:9'),
      );
      FlutterError.reportError(const FlutterErrorDetails(exception: 'in the build'));
      expect(shown, ['in the build']);
      expect(await Fita.flush(), isTrue);
      expect(net.errors, hasLength(1));
    } finally {
      FlutterError.onError = flutterBefore;
      FlutterError.presentError = presentBefore;
    }
  });

  test('the hook someone chained on top stays, and sends nothing after close', () async {
    final dispatcher = PlatformDispatcher.instance;
    final before = dispatcher.onError;
    dispatcher.onError = (error, stack) => true;
    try {
      await Fita.init(
        key: key,
        options: const FitaOptions(host: 'http://127.0.0.1:9'),
      );
      final ours = dispatcher.onError!;
      bool above(Object error, StackTrace stack) => ours(error, stack);
      dispatcher.onError = above;
      await Fita.close();
      expect(dispatcher.onError, above);
      expect(above(StateError('after'), StackTrace.current), isTrue, reason: 'whoever was already there still decides');
      expect(net.errors, isEmpty);
    } finally {
      dispatcher.onError = before;
    }
  });

  test('with captureErrors off, the app\'s hooks stay as they were', () async {
    final flutterBefore = FlutterError.onError;
    final platformBefore = PlatformDispatcher.instance.onError;
    await Fita.init(
      key: key,
      options: const FitaOptions(host: 'http://127.0.0.1:9', captureErrors: false),
    );
    expect(FlutterError.onError, flutterBefore);
    expect(PlatformDispatcher.instance.onError, platformBefore);
  });

  test('each Fita function reaches the client, with the level, the fields and the error', () async {
    await Fita.init(
      key: key,
      options: const FitaOptions(
        host: 'http://127.0.0.1:9',
        logLevel: 'debug',
        tracePropagationTargets: ['api.shop.example'],
      ),
    );
    expect(await Fita.ready(), isTrue);
    expect(Fita.flag('new-checkout', false), isTrue);
    expect(Fita.variant('price', 'a'), 'b');
    Fita.identify('u_1', email: 'ana@example.com', company: 'Shop X');
    Fita.screen('checkout');
    Fita.track('purchased', {'revenue': 129.9});
    Fita.debug('d', {'n': 1});
    Fita.info('i', {'n': 2});
    Fita.warn('w', {'n': 3});
    Fita.error('e', {'n': 4});
    final id = Fita.captureError(StateError('x'), fields: {'n': 5});
    expect(Fita.traceparent(Uri.parse('https://api.shop.example/x')), startsWith('00-'));
    expect(await Fita.flush(), isTrue);
    expect(
      [for (final l in net.items('/v1/logs')) (l['level'], l['message'], l['n'])],
      [('debug', 'd', 1), ('info', 'i', 2), ('warn', 'w', 3), ('error', 'e', 4)],
    );
    final event = net.errors.single;
    expect(event['event_id'], id);
    expect(event['extra'], {'n': 5});
    final sent = net.items('/v1/events');
    expect([for (final e in sent) e['type']], containsAllInOrder(['identify', 'pageview', 'event']));
    expect(sent.last['person_id'], 'u_1');
    Fita.consent(false);
    Fita.track('does not go out');
    expect(await Fita.flush(), isTrue);
    expect(net.items('/v1/events'), hasLength(sent.length));
  });

  test('the second init warns, and the app runs all the same', () async {
    const options = FitaOptions(host: 'http://127.0.0.1:9', capturePrint: false);
    await Fita.init(key: key, options: options);
    var ran = false;
    await Fita.init(key: key, options: options, appRunner: () => ran = true);
    expect(ran, isTrue);
    expect(device.printedText, contains('Fita.init was called again'));
  });

  test('a replaced route counts the new screen', () async {
    await Fita.init(
      key: key,
      options: const FitaOptions(host: 'http://127.0.0.1:9'),
    );
    final route = PageRouteBuilder<void>(
      pageBuilder: (_, _, _) => const SizedBox(),
      settings: const RouteSettings(name: '/paid'),
    );
    FitaNavigatorObserver().didReplace(newRoute: route);
    expect(await Fita.flush(), isTrue);
    expect(net.items('/v1/events').last['path'], '/paid');
  });

  test('with appRunner, print and debugPrint become logs', () async {
    await Fita.init(
      key: key,
      options: const FitaOptions(host: 'http://127.0.0.1:9'),
      appRunner: () {
        // ignore: avoid_print
        print('order 88231 confirmed');
        debugPrint('through debugPrint');
      },
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    Fita.info('direct', {'senha': 'x'});
    expect(await Fita.flush(), isTrue);
    final logs = net.items('/v1/logs');
    expect([for (final l in logs) l['message']], ['order 88231 confirmed', 'through debugPrint', 'direct']);
    expect([for (final l in logs) l['logger']], ['print', 'print', null]);
    expect(device.printed.where((l) => l.contains('order 88231')), isEmpty, reason: 'the SDK does not repeat print');
  });

  test(
    'the password in an object turned into text does not go out through print, debugPrint or FlutterError',
    () async {
      const login = {'senha': 'must-not-leak', 'id': 7};
      final flutterBefore = FlutterError.onError;
      FlutterError.onError = (_) {};
      try {
        await Fita.init(
          key: key,
          options: const FitaOptions(host: 'http://127.0.0.1:9'),
          appRunner: () {
            // ignore: avoid_print
            print(login);
            debugPrint(const JsonEncoder.withIndent('  ').convert(login));
          },
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        FlutterError.reportError(FlutterErrorDetails(exception: FlutterError('login $login')));
        expect(await Fita.flush(), isTrue);
        final messages = [for (final l in net.items('/v1/logs')) l['message']];
        expect(messages, contains('{senha: [redacted], id: 7}'));
        expect(messages.join(), contains('"senha": "[redacted]"'));
        expect(net.errors, hasLength(1));
        for (final s in net.sent) {
          expect(s.body, isNot(contains('must-not-leak')));
        }
      } finally {
        await Fita.close(Duration.zero);
        FlutterError.onError = flutterBefore;
      }
    },
  );

  test('the Navigator\'s screens: only a named page route', () async {
    await Fita.init(
      key: key,
      options: const FitaOptions(host: 'http://127.0.0.1:9'),
    );
    final observer = FitaNavigatorObserver();
    final home = PageRouteBuilder<void>(
      pageBuilder: (_, _, _) => const SizedBox(),
      settings: const RouteSettings(name: '/'),
    );
    final checkout = PageRouteBuilder<void>(
      pageBuilder: (_, _, _) => const SizedBox(),
      settings: const RouteSettings(name: '/checkout'),
    );
    final dialog = RawDialogRoute<void>(
      pageBuilder: (_, _, _) => const SizedBox(),
      settings: const RouteSettings(name: 'dialog'),
    );
    final anonymous = PageRouteBuilder<void>(pageBuilder: (_, _, _) => const SizedBox());
    observer
      ..didPush(home, null)
      ..didPush(checkout, home)
      ..didPush(dialog, checkout)
      ..didPop(dialog, checkout)
      ..didPush(anonymous, checkout)
      ..didPop(checkout, home);
    expect(await Fita.flush(), isTrue);
    final views = [
      for (final e in net.items('/v1/events'))
        if (e['type'] == 'pageview') e['path'],
    ];
    expect(views, ['/', '/checkout', '/']);
  });

  test('the app in the background saves the queue, and coming back is a warm start', () async {
    await Fita.init(
      key: key,
      options: const FitaOptions(host: 'http://127.0.0.1:9'),
    );
    final binding = TestWidgetsFlutterBinding.instance;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(await Fita.flush(), isTrue);
    final opens = [
      for (final e in net.items('/v1/events'))
        if (e['name'] == 'app.open') e['properties'],
    ];
    expect(opens.any((p) => deepEquals(p, {'cold': false})), isTrue, reason: '$opens');
  });

  test('no call throws without init', () async {
    Fita.debugClient = null;
    expect(Fita.flag('x', true), isTrue);
    expect(Fita.variant('x', 'a'), 'a');
    expect(Fita.captureError(StateError('x')), isNull);
    Fita.info('nothing');
    Fita.track('nothing');
    Fita.identify('u');
    expect(await Fita.ready(const Duration(milliseconds: 1)), isFalse);
    expect(await Fita.close(), isTrue);
    unawaited(Fita.flush());
  });

  test('a line printed as JSON becomes a log with its own level and fields', () async {
    await Fita.init(
      key: key,
      options: const FitaOptions(host: 'http://127.0.0.1:9'),
      appRunner: () {
        // ignore: avoid_print
        print('{"severity":"warning","msg":"low stock","sku":"A1","time":"2026-01-01","senha":"must-not-leak"}');
        // ignore: avoid_print
        print('{not json}');
      },
    );
    await Fita.flush();
    final [json, text] = net.items('/v1/logs');
    expect((json['level'], json['message'], json['sku'], json['logger']), ('warn', 'low stock', 'A1', 'print'));
    expect((json['senha'], json.containsKey('time')), ('[redacted]', false));
    expect((text['level'], text['message']), ('info', '{not json}'));
  });

  test('a call before init warns once, and one after it does not', () async {
    final lines = <String>[];
    final before = Fita.debugWarn;
    Fita.debugWarn = lines.add;
    addTearDown(() => Fita.debugWarn = before);
    Fita.info('too early');
    Fita.identify('u1');
    expect(Fita.flag('new-checkout', true), isTrue);
    expect(lines.single, contains('Fita.info was called before Fita.init finished'));
    Fita.debugReset();
    lines.clear();
    final early = Client(device: device, transport: net);
    Fita.debugClient = () => early;
    final starting = Fita.init(
      key: key,
      options: const FitaOptions(host: 'http://127.0.0.1:9'),
    );
    expect(early.isStarting, isTrue);
    Fita.warn('while it starts');
    expect(lines.single, contains('Fita.warn was called before'));
    lines.clear();
    await starting;
    expect(early.isStarting, isFalse);
    Fita.info('in time');
    await Fita.flush();
    expect([for (final l in net.items('/v1/logs')) l['message']], ['in time']);
    expect(lines, isEmpty);
  });
}
