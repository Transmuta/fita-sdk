import 'package:fita_sh/fita_sh.dart';
import 'package:fita_sh/src/client.dart';
import 'package:fita_sh/src/device.dart';
import 'package:fita_sh/src/transport.dart';
import 'package:fita_sh_logging/fita_sh_logging.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';

class _Device implements Device {
  @override
  Future<DeviceInfo> info() async => const DeviceInfo(appId: 'com.shop.app');
  @override
  Future<void> startNative(Map<String, Object?> config) async {}
  @override
  void scope(String? userId, Map<String, String> flags, String? screen) {}
  @override
  Future<bool> closeNative(Duration timeout) async => true;
  @override
  void print(String line) {}
  @override
  Future<AppStart?> nextStart() async => null;
  @override
  void drawn(Duration? ago) {}
  @override
  Future<bool?> isOnline() async => null;
}

class _Net extends Transport {
  final logs = <String>[];

  @override
  Future<SendResult> send(String url, Map<String, String> headers, List<int> body) async {
    if (url.endsWith('/v1/logs')) logs.add(String.fromCharCodes(body));
    return SendResult.sent;
  }

  @override
  Future<Response> call(String url, Map<String, String> headers, List<int> body, int limit) async =>
      Response(200, '{"flags":{}}'.codeUnits);

  @override
  Future<Response> get(String url, Map<String, String> headers, int limit) async => const Response(404, []);
}

class _User {
  const _User();

  @override
  String toString() => 'User(id: 7, senha: must-not-leak)';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Net net;

  setUp(() async {
    net = _Net();
    Fita.debugClient = () => Client(device: _Device(), transport: net);
    await Fita.init(
      key: 'fita_br_pub_test1234567890',
      options: const FitaOptions(host: 'http://127.0.0.1:9'),
    );
    Logger.root.level = Level.ALL;
  });
  tearDown(() async {
    await FitaLogging.detach();
    await Fita.close(Duration.zero);
    Fita.debugReset();
  });

  Future<String> sent() async {
    await Future<void>.delayed(Duration.zero);
    expect(await Fita.flush(), isTrue);
    return net.logs.join();
  }

  test('each record becomes a log at the equivalent level, with the logger and the error, through redaction', () async {
    FitaLogging.attach();
    Logger('shop').info('order 88231 confirmed');
    Logger('shop').fine('does not go out in production');
    Logger('shop.payment').severe('charge failed token=abc', StateError('gateway down'));
    Logger('').warning('no name');
    final all = await sent();
    expect(all, contains('"message":"order 88231 confirmed"'));
    expect(all, contains('"logger":"shop"'));
    expect(all, isNot(contains('does not go out in production')));
    expect(all, contains('"level":"error"'));
    expect(all, contains('"logger":"shop.payment"'));
    expect(all, contains('token=[redacted]'));
    expect(all, contains('"error":{"name":"StateError","message":"gateway down"}'));
    expect(all, contains('"level":"warn"'));
    expect(all, contains('"logger":"logging"'));
  });

  test('the stack given with the error goes with it', () async {
    FitaLogging.attach();
    final stack = StackTrace.fromString('#0      pay (package:shop/pay.dart:10:5)');
    Logger('shop').severe('charge failed', StateError('gateway down'), stack);
    Logger('shop').severe('and a text', 'gateway down', stack);
    final all = await sent();
    expect(all, contains('"stack":"#0      pay (package:shop/pay.dart:10:5)"'));
    expect(all, contains('"error":"gateway down"'));
  });

  test('the password in a map used as the message does not go out', () async {
    FitaLogging.attach();
    Logger('shop').info({'order': 7, 'senha': 'must-not-leak'});
    Logger('shop').info([
      {'senha': 'must-not-leak'},
    ]);
    final all = await sent();
    expect(all, contains('"message":"{order: 7, senha: [redacted]}"'));
    expect(all, contains('"message":"[{senha: [redacted]}]"'));
    expect(all, isNot(contains('must-not-leak')));
  });

  test('the password in an object turned into text does not go out', () async {
    FitaLogging.attach();
    Logger('shop').info(const _User());
    Logger('shop').info('login ${const {'senha': 'must-not-leak', 'id': 7}}');
    Logger('shop').severe('failed', const _User());
    final all = await sent();
    expect(all, contains('"message":"User(id: 7, senha: [redacted])"'));
    expect(all, contains('"message":"login {senha: [redacted], id: 7}"'));
    expect(all, contains('"error":"User(id: 7, senha: [redacted])"'));
    expect(all, isNot(contains('must-not-leak')));
  });

  test('a record the app builds with its own message keeps it', () async {
    FitaLogging.handle(LogRecord(Level.INFO, 'order paid', 'shop', null, null, null, const {'order': 7}));
    expect(await sent(), contains('"message":"order paid"'));
  });

  test('attaching again changes the logger, without sending twice, and detach stops it', () async {
    FitaLogging.attach();
    FitaLogging.attach();
    Logger('shop').info('only once');
    await FitaLogging.detach();
    Logger('shop').info('never');
    final all = await sent();
    expect('only once'.allMatches(all), hasLength(1));
    expect(all, isNot(contains('never')));
  });

  test('the logging level becomes Fita\'s', () {
    expect(FitaLogging.level(Level.FINEST), 'debug');
    expect(FitaLogging.level(Level.CONFIG), 'debug');
    expect(FitaLogging.level(Level.INFO), 'info');
    expect(FitaLogging.level(Level.WARNING), 'warn');
    expect(FitaLogging.level(Level.SEVERE), 'error');
    expect(FitaLogging.level(Level.SHOUT), 'error');
  });

  test('without init, nothing happens', () async {
    await Fita.close(Duration.zero);
    Fita.debugReset();
    FitaLogging.attach();
    Logger('shop').info('nothing');
    await Future<void>.delayed(Duration.zero);
    expect(net.logs, isEmpty);
  });
}
