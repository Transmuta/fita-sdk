// The command `dart run fita_sh:symbols`: sends Fita the `.symbols` files that `flutter build` writes with
// `--split-debug-info`, so that an error's stack arrives with the function, the file and the line.
//
// It runs in CI or on the machine that builds the app, and never inside it: the app does not import this file, and
// the key here is the **secret** one (`FITA_KEY`). Each file goes gzipped to `POST /v1/symbols`, and Fita finds it by
// the build id, which the SDK sends with the error. The command only ends with 0 when Fita has read all of them. The
// key never goes to the console nor to the address.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'client.dart' show userAgent;
import 'keys.dart';
import 'text.dart';

/// The cap on one upload, in bytes (already gzipped).
const maxUpload = 95 * 1000 * 1000;

/// The command's help.
const symbolsUsage = '''
Sends Fita the symbols of the Flutter build, so that the errors' stacks arrive with file and line.

  FITA_KEY=<the project's secret key> dart run fita_sh:symbols [<folder>] [--release <version>]

  <folder>     the one from flutter build's --split-debug-info (default: build/symbols)
  --release    the app's version, as the SDK sends it: 2.14.1+88
               (default: FITA_RELEASE, or the version: line of pubspec.yaml)

FITA_KEY is the secret key (fita_br_sec_…), from the CI environment: the public one, which goes in the app, does not
work here. FITA_HOST changes Fita's address.''';

class _Failure implements Exception {
  _Failure(this.message, [this.code = 1]);

  final String message;
  final int code;
}

class _Answer {
  _Answer(this.status, this.retryAfter, this.body);

  final int status;
  final Duration? retryAfter;
  final Map<String, Object?> body;

  String get message {
    final error = body['error'];
    final text = error is Map ? error['message'] ?? error['code'] : null;
    return text is String && text.isNotEmpty ? text : 'Fita answered $status';
  }
}

/// The command, with the environment, the folder, the console and the wait that the tests replace.
class SymbolsCommand {
  /// The command with what belongs to the process, except what is passed in.
  SymbolsCommand({
    Map<String, String>? environment,
    Directory? directory,
    void Function(String line)? out,
    void Function(String line)? err,
    Future<void> Function(Duration time)? sleep,
  }) : _environment = environment ?? Platform.environment,
       _directory = directory ?? Directory.current,
       _rawOut = out ?? stdout.writeln,
       _rawErr = err ?? stderr.writeln,
       _sleep = sleep ?? Future<void>.delayed;

  final Map<String, String> _environment;
  final Directory _directory;
  final void Function(String line) _rawOut;
  final void Function(String line) _rawErr;
  final Future<void> Function(Duration time) _sleep;

  // how often to ask whether it is ready, and until when
  static const _every = Duration(seconds: 2);
  static const _polls = 450;
  static const _retries = 3;

  // what goes to the console never carries the key, not even when the answer gives it back
  String _clean(String line) => _key.isEmpty ? line : line.replaceAll(_key, '[redacted]');
  void _out(String line) => _rawOut(_clean(line));
  void _err(String line) => _rawErr(_clean(line));

  String _key = '';
  late String _host;
  late HttpClient _http;

  /// Runs with [args] and returns the exit code: 0 only with every file read by Fita.
  Future<int> run(List<String> args) async {
    _http = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30)
      // without TLS (only on the machine itself), the key does not go through the environment's proxy
      ..findProxy = ((url) =>
          url.isScheme('https') ? HttpClient.findProxyFromEnvironment(url, environment: _environment) : 'DIRECT');
    try {
      return await _run(args);
    } on _Failure catch (e) {
      _err('[fita] ${e.message}');
      return e.code;
    } finally {
      _http.close(force: true);
    }
  }

  Future<int> _run(List<String> args) async {
    String? folder;
    String? release;
    for (var i = 0; i < args.length; i++) {
      final arg = args[i];
      if (arg == '-h' || arg == '--help') {
        _out(symbolsUsage);
        return 0;
      } else if (arg == '--release' && i + 1 < args.length) {
        release = args[++i];
      } else if (arg.startsWith('--release=')) {
        release = arg.substring('--release='.length);
      } else if (arg.startsWith('-') || folder != null) {
        throw _Failure('did not understand "$arg".\n\n$symbolsUsage', 64);
      } else {
        folder = arg;
      }
    }
    _readKey();
    final files = _files(folder ?? 'build/symbols');
    final version = firstText([release, _environment['FITA_RELEASE'], _pubspecVersion()]);
    if (version == null) {
      _out('[fita] without the app\'s version (--release): the stack is translated all the same, by the build id.');
    }
    for (final file in files) {
      await _send(file, version);
    }
    return 0;
  }

  void _readKey() {
    final key = parseKey(_environment['FITA_KEY']);
    if (!key.ok) throw _Failure('${key.error}. Put the project\'s secret key in FITA_KEY.');
    if (key.kind != 'secret') {
      throw _Failure(
        'the key in FITA_KEY is the public one, which goes in the app and cannot send symbols. Use the secret one '
        '(fita_${key.region}_sec_…), kept in the CI secrets.',
      );
    }
    final option = firstText([_environment['FITA_HOST']]);
    final host = option == null ? regionHost(key.region!) : safeHost(option);
    if (host == null) {
      throw _Failure('FITA_HOST must use HTTPS (HTTP only for the machine itself): the key cannot go unencrypted.');
    }
    _key = key.value!;
    _host = host;
  }

  List<File> _files(String folder) {
    final root = Directory(folder).isAbsolute ? Directory(folder) : Directory('${_directory.path}/$folder');
    if (!root.existsSync()) {
      throw _Failure(
        'the folder $folder does not exist. Build the app with flutter build … --split-debug-info=$folder.',
      );
    }
    final found = [
      for (final entry in root.listSync(recursive: true))
        if (entry is File && entry.path.endsWith('.symbols')) entry,
    ]..sort((a, b) => a.path.compareTo(b.path));
    // on iOS, Dart lives in App.framework, and Fita finds it by the UUID of its dSYM
    final ios = found.where((f) => _name(f).startsWith('app.ios')).toList();
    if (ios.isNotEmpty) {
      _out(
        '[fita] ${ios.map(_name).join(', ')}: on iOS, the stack is translated by the dSYM of App.framework, which goes '
        'through the Xcode build phase (https://fita.sh/docs/sdk). This file was not sent.',
      );
      found.removeWhere(ios.contains);
    }
    if (found.isEmpty) {
      throw _Failure('no .symbols to send in $folder. Build the app with flutter build … --split-debug-info=$folder.');
    }
    return found;
  }

  static String _name(File file) => file.uri.pathSegments.last;

  // the version as the SDK sends it: the version and the build, or only the version when both are the same
  String? _pubspecVersion() {
    final file = File('${_directory.path}/pubspec.yaml');
    if (!file.existsSync()) return null;
    final line = RegExp(r'''^version:\s*["']?([^\s"'#]+)''', multiLine: true).firstMatch(file.readAsStringSync());
    final version = line?.group(1);
    if (version == null) return null;
    final plus = version.indexOf('+');
    return plus > 0 && version.substring(0, plus) == version.substring(plus + 1) ? version.substring(0, plus) : version;
  }

  Future<void> _send(File file, String? release) async {
    final name = _name(file);
    final body = gzip.encode(file.readAsBytesSync());
    if (body.length > maxUpload) {
      throw _Failure(
        '$name is over 95 MB compressed. Send it with sentry-cli debug-files upload (https://fita.sh/docs/sdk).',
      );
    }
    final query = {'name': name, 'release': ?release}.entries.map((e) => '${e.key}=${Uri.encodeComponent(e.value)}');
    var answer = await _ask(name, 'POST', '/v1/symbols?${query.join('&')}', body);
    for (var i = 0; answer.body['state'] == 'processing'; i++) {
      final id = answer.body['id'];
      if (id is! String || i >= _polls) {
        throw _Failure('$name: Fita is still reading the file after 15 minutes. Run it again later.');
      }
      await _sleep(_every);
      answer = await _ask(name, 'GET', '/v1/symbols/${Uri.encodeComponent(id)}', null);
    }
    if (answer.body['state'] != 'ready') throw _Failure('$name: ${answer.message}');
    _out('[fita] $name: ready${release == null ? '' : ' (version $release)'}.');
  }

  // a request, again up to 3 times when Fita is unreachable or the network drops
  Future<_Answer> _ask(String name, String method, String path, List<int>? body) async {
    for (var attempt = 0; ; attempt++) {
      _Answer? answer;
      var problem = '';
      try {
        answer = await _request(method, path, body);
      } on IOException catch (e) {
        problem = 'no answer from $_host (${e.runtimeType})';
      } on TimeoutException {
        problem = 'no answer from $_host in time';
      }
      if (answer != null) {
        if (answer.status >= 300 && answer.status < 400) {
          throw _Failure('$name: $_host answered with a redirect, which the command does not follow. Check FITA_HOST.');
        }
        if (answer.status < 500) {
          // a 422 is the file Fita could not read, and the rest of the 4xx, the rejection: repeating does not change it
          if (answer.status >= 400) throw _Failure('$name: ${answer.message}');
          return answer;
        }
        problem = answer.message;
      }
      if (attempt >= _retries) throw _Failure('$name: $problem. Gave up after ${_retries + 1} attempts.');
      final wait = answer?.retryAfter ?? Duration(seconds: 2 << attempt);
      _out('[fita] $name: $problem. Trying again in ${wait.inSeconds} s.');
      await _sleep(wait);
    }
  }

  Future<_Answer> _request(String method, String path, List<int>? body) async {
    final request = await _http.openUrl(method, Uri.parse('$_host$path'));
    request
      ..followRedirects = false
      ..headers.set('authorization', 'Bearer $_key')
      ..headers.set('user-agent', userAgent)
      ..headers.set('content-type', 'application/octet-stream')
      ..contentLength = body?.length ?? 0;
    if (body != null) request.add(body);
    // the upload of a large file on a slow network, plus the 25 s Fita waits for the read
    final response = await request.close().timeout(const Duration(minutes: 10));
    final text = await utf8.decodeStream(response.timeout(const Duration(minutes: 1)));
    Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException {
      // a proxy in the middle answered something else
    }
    final after = int.tryParse(response.headers.value('retry-after') ?? '');
    return _Answer(
      response.statusCode,
      after == null || after < 0 ? null : Duration(seconds: after > 300 ? 300 : after),
      json is Map<String, Object?> ? json : const {},
    );
  }
}
