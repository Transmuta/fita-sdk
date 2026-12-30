// The steps of the end-to-end test (e2e/README.md, "On mobile"), run inside the real app:
//
//   adb shell am start -n sh.fita.scenario.flutter/.MainActivity \
//       --es step scenario --es key fita_br_pub_… --es host http://127.0.0.1:… --es release run…
//
// MainActivity passes what came in the Intent to main (Dart's arguments). Each step checks the SDK's answer and
// ends by writing the result (ok or not, and each check) to Logcat, through MainActivity, where e2e/flutter.sh
// reads it. The app turns the SDK on the way a customer's app would: Fita.init around runApp, and Fita.observer
// on the Navigator.

import 'dart:async';
import 'dart:io';

import 'package:fita_sh/fita_sh.dart';
import 'package:fita_sh_replay/fita_sh_replay.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'replay.dart';

const _channel = MethodChannel('scenario');

/// What the SDKs kept in the app's folder: `dart`, `native` and, at launch, `atOpen`.
Future<Map<String, Object?>> _files() async => (await _channel.invokeMapMethod<String, Object?>('files')) ?? const {};

/// An app error with the cause in the `cause` field, as is the custom in Dart.
class GatewayError implements Exception {
  GatewayError(this.message, this.cause);

  final String message;
  // ignore: unreachable_from_main (the SDK reads the cause by the field's name)
  final Object? cause;

  @override
  String toString() => message;
}

class _Run {
  _Run(List<String> args) {
    for (final a in args) {
      final eq = a.indexOf('=');
      if (eq > 0) values[a.substring(0, eq)] = a.substring(eq + 1);
    }
  }

  final values = <String, String>{};
  final lines = <String>[];
  bool ok = true;

  String get(String name) => values[name] ?? '';

  void expect(String what, bool condition) {
    lines.add('${condition ? '✓' : '✕'} $what');
    if (!condition) ok = false;
  }

  Future<void> report() async {
    await _channel.invokeMethod<void>('result', {'ok': ok, 'lines': lines.join('\n')});
  }
}

final _navigator = GlobalKey<NavigatorState>();

// the Navigator, ready. Without waiting for the first frame on the screen: the test's emulator belongs to other
// tests too, and the app may be behind another one, without drawing (the SDK has to work all the same)
Future<void> _navigatorReady() async {
  for (var i = 0; i < 100 && _navigator.currentState == null; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

class Shop extends StatelessWidget {
  const Shop({super.key});

  @override
  Widget build(BuildContext context) {
    return WidgetsApp(
      color: const Color(0xFF1B1B1B),
      navigatorKey: _navigator,
      navigatorObservers: [Fita.observer],
      initialRoute: '/',
      onGenerateRoute: (settings) => PageRouteBuilder<void>(
        settings: settings,
        pageBuilder: (_, animation, _) {
          // a page that is slow to build, once
          if (settings.name == '/slow' && animation.value == 0) sleep(const Duration(milliseconds: 300));
          return Center(child: Text('screen ${settings.name}', textDirection: TextDirection.ltr));
        },
      ),
    );
  }
}

Future<void> main(List<String> args) async {
  final run = _Run(args);
  // the recording's step has a Fita of its own, inside the app
  final fita = run.get('step') == 'replay' ? await ReplayFita.open() : null;
  final options = FitaOptions(
    host: fita?.host ?? run.get('host'),
    release: run.get('release'),
    tracePropagationTargets: const ['api.shop.example'],
    keepProperties: const ['plan'],
    redact: const FitaRedact(allow: ['token_count']),
    beforeSend: (item) {
      // the device's traces, for e2e/flutter.sh starts
      if (item.kind == 'span') unawaited(_channel.invokeMethod<void>('span', item.data['name']));
      return item;
    },
  );
  // 1. init with the public key, the host and the run, around runApp. The steps run inside the app, like a real
  // app's code (in runApp's zone, where the SDK catches print)
  await Fita.init(
    key: run.get('key'),
    options: options,
    appRunner: () {
      if (fita == null) {
        FitaReplay.install();
        runApp(const Shop());
        unawaited(_step(run));
      } else {
        FitaReplay.ignoreScreens(const ['/pin-*']);
        run.expect('FitaReplay.install(): true', FitaReplay.install());
        runApp(const ReplayApp());
        unawaited(_step(run, fita));
      }
    },
  );
}

Future<void> _step(_Run run, [ReplayFita? fita]) async {
  // opened by the icon: there is nothing to do, only to be open
  if (run.get('step').isEmpty) return;
  try {
    switch (run.get('step')) {
      case 'open':
        run.expect('the app opened', true);
      case 'scenario':
        await _scenario(run);
      case 'crash':
        await _crash(run);
        return;
      case 'reopen':
        await _reopen(run);
      case 'traces':
        await _traces(run);
      case 'replay':
        await ReplaySteps(fita!, run.expect, run.lines.add).run();
      default:
        run.expect('known step: ${run.get('step')}', false);
    }
  } catch (e) {
    run.expect('the step ran without an error: $e', false);
  }
  await run.report();
}

Future<void> _scenario(_Run run) async {
  final release = run.get('release');
  // 2. before the flags arrive, the fallback; then, ready
  run.expect("flag('new-checkout', false) before the flags: false", !Fita.flag('new-checkout', false));
  run.expect('ready(5000): true', await Fita.ready(const Duration(seconds: 5)));
  // 3. the user, and their flags
  Fita.identify('u_4932', email: 'ana@example.com', company: 'Shop X', properties: {'plan': 'pro'});
  run.expect('ready(5000) after identify: true', await Fita.ready(const Duration(seconds: 5)));
  // 4. the flag marked for mobile is on; the server's does not arrive
  run.expect("flag('new-checkout', false): true", Fita.flag('new-checkout', false));
  run.expect("flag('internal-limit', false): false", !Fita.flag('internal-limit', false));
  // 5. the checkout screen, through the Navigator (Fita.observer counts it by itself). The time of a screen is only
  // measured after the app's first one is drawn, which an app behind another may never be
  await _navigatorReady();
  await WidgetsBinding.instance.waitUntilFirstFrameRasterized.timeout(const Duration(seconds: 10), onTimeout: () {});
  unawaited(_navigator.currentState!.pushNamed('/checkout'));
  await Future<void>.delayed(const Duration(milliseconds: 100));
  run.expect('the checkout screen opened', _navigator.currentState!.canPop());
  // 6. the event, the log with what cannot go out and the error with a cause
  Fita.track('purchased', {'revenue': 129.9, 'order': 88231});
  Fita.info('charging order', {
    'order': 88231,
    'password': 'must-not-leak',
    'cpf': '529.982.247-25',
    'prompt_tokens': 812,
    'hasPassword': true,
    'token_count': 3,
    'reset_token': 482913,
  });
  // the credential in the middle of the text, and a text built to hang a regular expression
  final watch = Stopwatch()..start();
  Fita.info('Bearer must-not-leak1 in /x?${'key' * 10000} a=1');
  final took = watch.elapsedMilliseconds;
  run.expect('a 30 KB text does not hold up the app ($took ms)', took < 1000);
  final id = Fita.captureError(
    GatewayError('gateway down $release', StateError('database timeout')),
    fields: {'order': 88231},
  );
  run.expect('captureError returns the event id', id != null);
  // 7. the log the SDK catches by itself: the app's debugPrint
  debugPrint('order 88231 confirmed');
  await Future<void>.delayed(const Duration(milliseconds: 200));
  // 8. the traceparent for the app's API, with the device's mark
  run.expect(
    'the traceparent carries the device\'s mark',
    RegExp(
      r'^00-[0-9a-f]{32}-f17af17a[0-9a-f]{8}-01$',
    ).hasMatch(Fita.traceparent(Uri.parse('https://api.shop.example/order')) ?? ''),
  );
  // 9. a request for the device traces, to a shop inside the app itself
  run.expect('the shop answered', await _order() == 200);
  // in release, Flutter says when a frame was over up to 1 s later
  await Future<void>.delayed(const Duration(seconds: 2));
  // 10. close
  run.expect('close(10000): true', await Fita.close(const Duration(seconds: 10)));
}

/// The status of an order, asked to a server that the app itself opens.
Future<int> _order() async {
  final shop = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  shop.listen((request) => unawaited(request.response.close()));
  final client = HttpClient();
  final url = Uri.parse('http://127.0.0.1:${shop.port}/orders/8123?token=must-not-leak');
  final request = Fita.request('GET', url);
  try {
    final response = await (await client.getUrl(url)).close();
    request.answered(response.statusCode);
    await response.drain<void>();
    return response.statusCode;
  } catch (e) {
    request.failed(e);
    return 0;
  } finally {
    client.close(force: true);
    await shop.close(force: true);
  }
}

/// An error escapes unhandled in a task of the app's, as in a real app: Flutter writes the error and the app
/// carries on (that is how it is without the SDK), and the error is kept on the device (the test took the
/// internet away). Then the Java part of the app crashes: the process goes down, and the Android SDK keeps that
/// one too.
Future<void> _crash(_Run run) async {
  final release = run.get('release');
  await _navigatorReady();
  Timer.run(() => throw StateError('unhandled crash $release'));
  await Future<void>.delayed(const Duration(seconds: 3));
  run.expect('the app stayed up after the Dart error, as without the SDK', true);
  final files = await _files();
  run.expect('the Dart error was kept on the device', '${files['dart']}'.contains('unhandled crash $release'));
  await run.report();
  await _channel.invokeMethod<void>('crashNative', {'message': 'native crash $release'});
}

/// The next launch: both errors had been kept, and the SDK sends both.
Future<void> _reopen(_Run run) async {
  final release = run.get('release');
  final before = await _files();
  final atOpen = (before['atOpen'] as Map<Object?, Object?>?) ?? const {};
  run.expect('the Dart error was there at launch', '${atOpen['dart']}'.contains('unhandled crash $release'));
  run.expect(
    'the error from the Java part was there at launch',
    '${atOpen['native']}'.contains('native crash $release'),
  );
  run.expect('close(10000): true (the kept errors were sent)', await Fita.close(const Duration(seconds: 10)));
  final after = await _files();
  run.expect('the Dart error left the device', !'${after['dart']}'.contains('unhandled crash'));
  run.expect('the error from the Java part left the device', !'${after['native']}'.contains('native crash'));
}

/// The device's traces: three screens, one of them slow, and requests that end in each way. What arrived is checked by
/// e2e/fake_fita.py traces.
Future<void> _traces(_Run run) async {
  const pause = Duration(seconds: 1);
  final shop = Uri.parse(run.get('host')).replace(port: Uri.parse(run.get('host')).port + 8);
  await _navigatorReady();
  // the first screen is drawn, and Fita has said how much to send
  await Future<void>.delayed(pause * 3);
  final navigator = _navigator.currentState!;
  unawaited(navigator.pushNamed('/checkout'));
  await Future<void>.delayed(pause);
  unawaited(navigator.pushNamed('/slow'));
  await Future<void>.delayed(pause);
  navigator.pop();
  await Future<void>.delayed(pause);

  final client = HttpClient();
  Future<Object> call(String method, Uri url, {Duration? timeout, Duration? abort}) async {
    final request = Fita.request(method, url);
    try {
      final out = await client.openUrl(method, url);
      final header = request.traceparent;
      if (header != null) out.headers.set('traceparent', header);
      if (abort != null) Timer(abort, out.abort);
      final answer = out.close();
      final response = await (timeout == null ? answer : answer.timeout(timeout));
      request.answered(response.statusCode);
      await response.drain<void>();
      return response.statusCode;
    } catch (e) {
      request.failed(e);
      return '${e.runtimeType}';
    }
  }

  Uri at(String path) => shop.resolve(path);
  run.expect('GET: 200', await call('GET', at('/orders/8123?token=must-not-leak')) == 200);
  run.expect('POST: 200', await call('POST', at('/pay')) == 200);
  run.expect('a late answer: 200', await call('GET', at('/wait/300')) == 200);
  run.expect('503', await call('GET', at('/fail/503')) == 503);
  final nobody = await call('GET', at('/nobody').replace(port: shop.port + 1));
  run.expect('nobody on the other side: $nobody', nobody is String);
  final aborted = await call('GET', at('/wait/5000'), abort: const Duration(milliseconds: 250));
  run.expect('the app gave up: $aborted', aborted is String);
  final tooLate = await call('GET', at('/wait/5001'), timeout: const Duration(milliseconds: 500));
  run.expect('the time ran out: $tooLate', tooLate is String);
  client.close(force: true);
  run.expect('close(10000): true', await Fita.close(const Duration(seconds: 10)));
}
