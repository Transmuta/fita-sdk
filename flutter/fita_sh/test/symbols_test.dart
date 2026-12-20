// `dart run fita_sh:symbols` against a server on the machine itself, which keeps what arrived and answers what the
// test tells it to, through the real door (https://fita.sh/docs/sdk, "Symbols").

import 'dart:convert';
import 'dart:io';

import 'package:fita_sh/src/symbols.dart';
import 'package:flutter_test/flutter_test.dart';

const _secret = 'fita_br_sec_test1234567890';

typedef _Got = ({String method, Uri url, String? auth, List<int> body});
typedef _Reply = ({int status, Map<String, Object?> body, Map<String, String> headers});

_Reply _reply(int status, Map<String, Object?> body, [Map<String, String> headers = const {}]) =>
    (status: status, body: body, headers: headers);

final _ready = _reply(200, {'id': 'up1', 'state': 'ready', 'files': 1, 'release': '2.14.1+88'});

void main() {
  late HttpServer server;
  late Directory app;
  final got = <_Got>[];
  final waits = <Duration>[];
  final console = <String>[];
  var replies = <_Reply>[];
  void Function()? onRequest;
  String? raw; // in place of the answer's JSON

  setUp(() async {
    got.clear();
    waits.clear();
    console.clear();
    replies = [];
    onRequest = null;
    raw = null;
    app = Directory.systemTemp.createTempSync('fita-symbols-');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      onRequest?.call();
      final body = [for (final chunk in await request.toList()) ...chunk];
      got.add((method: request.method, url: request.uri, auth: request.headers.value('authorization'), body: body));
      final r = replies.length > 1 ? replies.removeAt(0) : replies.first;
      request.response.statusCode = r.status;
      r.headers.forEach(request.response.headers.set);
      request.response.write(raw ?? jsonEncode(r.body));
      await request.response.close();
    });
  });
  tearDown(() async {
    await server.close(force: true);
    app.deleteSync(recursive: true);
  });

  void write(String name, String text) => File('${app.path}/$name')
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  Future<int> run(List<String> args, {Map<String, String> env = const {}}) async {
    final code = await SymbolsCommand(
      environment: {'FITA_KEY': _secret, 'FITA_HOST': 'http://127.0.0.1:${server.port}', ...env},
      directory: app,
      out: console.add,
      err: console.add,
      sleep: (t) async => waits.add(t),
    ).run(args);
    expect(console.join('\n'), isNot(contains('test1234567890')), reason: 'the key never goes to the console');
    for (final g in got) {
      expect('${g.url}', isNot(contains('test1234567890')), reason: 'nor to the address');
    }
    return code;
  }

  String said() => console.join('\n');

  test('sends each .symbols gzipped, with the version from pubspec', () async {
    replies = [_ready];
    write('pubspec.yaml', 'name: shop\nversion: 2.14.1+88 # the shop\'s\n');
    write('build/symbols/app.android-arm64.symbols', 'ELF arm64');
    write('build/symbols/app.android-x64.symbols', 'ELF x64');
    write('build/symbols/notes.txt', 'does not go');
    expect(await run([]), 0);
    expect(got, hasLength(2));
    expect([for (final g in got) utf8.decode(gzip.decode(g.body))], ['ELF arm64', 'ELF x64']);
    expect(got.first.method, 'POST');
    expect(got.first.auth, 'Bearer $_secret');
    expect('${got.first.url}', '/v1/symbols?name=app.android-arm64.symbols&release=2.14.1%2B88');
    expect(said(), contains('app.android-x64.symbols: ready'));
  });

  test(
    'the version: --release wins over FITA_RELEASE, which wins over pubspec; a version equal to the build goes once',
    () async {
      replies = [_ready];
      write('pubspec.yaml', 'version: 3.0.0+3.0.0\n');
      write('s/a.symbols', 'x');
      expect(await run(['s', '--release', '9 beta'], env: {'FITA_RELEASE': '8'}), 0);
      expect(await run(['s'], env: {'FITA_RELEASE': '8'}), 0);
      expect(await run(['s']), 0);
      expect([for (final g in got) g.url.query.split('release=').last], ['9%20beta', '8', '3.0.0']);
    },
  );

  test('on a 202, asks every 2 seconds until it is ready', () async {
    final processing = {'id': 'up 1', 'state': 'processing'};
    replies = [_reply(202, processing), _reply(200, processing), _ready];
    write('s/a.symbols', 'x');
    expect(await run(['s']), 0);
    expect(
      [for (final g in got) '${g.method} ${g.url.path}'],
      ['POST /v1/symbols', 'GET /v1/symbols/up%201', 'GET /v1/symbols/up%201'],
    );
    expect(got.last.auth, 'Bearer $_secret');
    expect(waits, const [Duration(seconds: 2), Duration(seconds: 2)]);
  });

  test('on a 422, and on a GET that says failed, shows Fita\'s sentence and exits with an error', () async {
    write('s/a.symbols', 'x');
    final failed = {
      'id': 'up1',
      'state': 'failed',
      'error': {'code': 'no_debug_id', 'message': 'The file does not have the build id.'},
    };
    replies = [_reply(422, failed)];
    expect(await run(['s']), 1);
    expect(said(), contains('a.symbols: The file does not have the build id.'));
    expect(got, hasLength(1));
    console.clear();
    replies = [
      _reply(202, {'id': 'up1', 'state': 'processing'}),
      _reply(200, failed),
    ];
    expect(await run(['s']), 1);
    expect(said(), contains('The file does not have the build id.'));
  });

  test('on a 503, waits for Retry-After and tries again, up to 3 times', () async {
    write('s/a.symbols', 'x');
    final busy = _reply(
      503,
      {
        'error': {'code': 'unavailable', 'message': 'Try again in a moment.'},
      },
      {'retry-after': '7'},
    );
    replies = [busy, _ready];
    expect(await run(['s']), 0);
    expect(waits, const [Duration(seconds: 7)]);
    got.clear();
    replies = [busy];
    expect(await run(['s']), 1);
    expect(got, hasLength(4));
    expect(said(), contains('Gave up after 4 attempts'));
  });

  test('with Fita out of reach, tries again and says where it was sending to', () async {
    write('s/a.symbols', 'x');
    expect(await run(['s'], env: {'FITA_HOST': 'http://127.0.0.1:1'}), 1);
    expect(waits, const [Duration(seconds: 2), Duration(seconds: 4), Duration(seconds: 8)]);
    expect(said(), contains('no answer from http://127.0.0.1:1'));
    expect(said(), contains('Gave up after 4 attempts'));
  });

  test('a read that does not end in 15 minutes, and an answer that is not Fita\'s, are errors', () async {
    write('s/a.symbols', 'x');
    replies = [
      _reply(202, {'id': 'up1', 'state': 'processing'}),
    ];
    expect(await run(['s']), 1);
    expect(waits.fold(Duration.zero, (a, b) => a + b), const Duration(minutes: 15));
    expect(said(), contains('is still reading'));
    raw = '<html>wi-fi portal</html>';
    expect(await run(['s']), 1);
    expect(said(), contains('a.symbols: Fita answered 202'));
  });

  test('a rejection (401, 403, 413) and a redirect are not repeated', () async {
    write('s/a.symbols', 'x');
    for (final status in [400, 401, 403, 413]) {
      got.clear();
      replies = [
        _reply(status, {
          'error': {'code': 'x', 'message': 'rejected $status'},
        }),
      ];
      expect(await run(['s']), 1);
      expect(got, hasLength(1));
      expect(said(), contains('rejected $status'));
    }
    got.clear();
    replies = [
      _reply(302, {}, {'location': 'http://127.0.0.1:${server.port}/another'}),
    ];
    expect(await run(['s']), 1);
    expect(got, hasLength(1));
  });

  test('the public key, the API one, a missing one and HTTP from outside are rejected before sending', () async {
    write('s/a.symbols', 'x');
    replies = [_ready];
    expect(await run(['s'], env: {'FITA_KEY': 'fita_br_pub_test1234567890'}), 1);
    expect(said(), contains('is the public one'));
    expect(await run(['s'], env: {'FITA_KEY': 'fita_br_api_test1234567890'}), 1);
    expect(await run(['s'], env: {'FITA_KEY': ''}), 1);
    expect(said(), contains('no key'));
    expect(await run(['s'], env: {'FITA_HOST': 'http://collector.example'}), 1);
    expect(said(), contains('HTTPS'));
    expect(got, isEmpty);
  });

  test('without the folder, without .symbols or with an argument that does not exist, exits with an error', () async {
    replies = [_ready];
    expect(await run([]), 1);
    expect(said(), contains('the folder build/symbols does not exist'));
    write('s/app.ios-arm64.symbols', 'x');
    expect(await run(['s']), 1);
    expect(said(), contains('dSYM of App.framework'));
    expect(await run(['s', '--nothing']), 64);
    expect(await run(['--help']), 0);
    expect(got, isEmpty);
  });

  // the command in a real process, in plain Dart, as in a customer's CI
  Future<(int, String)> command({Map<String, String> env = const {}}) async {
    final dart = '${Platform.environment['FLUTTER_ROOT']}/bin/cache/dart-sdk/bin/dart';
    final result = await Process.run(
      dart,
      ['run', 'bin/symbols.dart', '${app.path}/s'],
      environment: {'FITA_KEY': _secret, 'FITA_HOST': 'http://127.0.0.1:${server.port}', ...env},
    );
    return (result.exitCode, '${result.stdout}${result.stderr}');
  }

  test('the key does not follow a redirect, in the upload or in the question', () async {
    write('s/a.symbols', 'x');
    final stolen = <String>[];
    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    other.listen((request) async {
      stolen.add('${request.uri} ${request.headers.value('authorization')}');
      request.response.write('{"state":"ready"}');
      await request.response.close();
    });
    for (final status in [301, 302, 303, 307, 308]) {
      final away = _reply(status, {}, {'location': 'http://127.0.0.1:${other.port}/v1/symbols'});
      for (final answers in [
        [away],
        [
          _reply(202, {'id': 'up1', 'state': 'processing'}),
          away,
        ],
      ]) {
        replies = answers;
        expect(await run(['s']), 1);
        expect(said(), contains('redirect'));
      }
    }
    await other.close(force: true);
    expect(stolen, isEmpty);
  });

  test('the key does not show up in ps or in the process output', () async {
    write('s/a.symbols', 'x');
    replies = [_ready];
    final seen = <String>[];
    onRequest = () => seen.add('${Process.runSync('ps', ['-axww', '-o', 'args']).stdout}');
    final own = 'fita_br_sec_${pid}x${DateTime.now().microsecondsSinceEpoch}';
    final (code, text) = await command(env: {'FITA_KEY': own});
    expect(code, 0, reason: text);
    expect(seen.single, contains('symbols'));
    expect(got.single.auth, 'Bearer $own');
    expect(seen.single, isNot(contains(own)));
    expect(text, isNot(contains(own)));
    // not even when the answer gives it back
    replies = [
      _reply(422, {
        'state': 'failed',
        'error': {'code': 'x', 'message': 'got Bearer $_secret'},
      }),
    ];
    expect(await run(['s']), 1);
    expect(said(), contains('got Bearer [redacted]'));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('HTTP to the machine itself does not go through the environment\'s proxy', () async {
    write('s/a.symbols', 'x');
    replies = [_ready];
    final stolen = <String>[];
    final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    proxy.listen((request) async {
      stolen.add('${request.uri}');
      await request.response.close();
    });
    expect(await run(['s'], env: {'http_proxy': 'http://127.0.0.1:${proxy.port}'}), 0);
    await proxy.close(force: true);
    expect(stolen, isEmpty, reason: 'the key would go in clear text to the proxy');
  });
}
