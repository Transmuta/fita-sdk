// The image of the compiled code that the error carries, with the stack of addresses from `--split-debug-info`: it is
// how Fita finds the build's `.symbols` (https://fita.sh/docs/sdk, "Symbols").

import 'dart:io';

import 'package:fita_sh/src/client.dart';
import 'package:fita_sh/src/options.dart';
import 'package:fita_sh/src/stack.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

// the stack of a real AOT program (Dart 3.14, --save-debugging-info), with two frames
const _build = '9114bd0c58f57aebca842f5a3bfcbb40';

String _stack({String os = 'linux', String? build = _build, String base = '7523ef37f000'}) => [
  '*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***',
  'pid: 231971, tid: 128797194581696, name DartWorker',
  'os: $os arch: x64 comp: no sim: no',
  if (build != null) "build_id: '$build'",
  'isolate_dso_base: $base, vm_dso_base: 0',
  'isolate_instructions: 7523ef3b7000, vm_instructions: 0',
  '    #00 abs 00007523ef3ebdd8 virt 000000000006cdd8 _kDartSnapshotText+0x34dd8',
  '    #01 abs 00007523ef3f4f1c virt 0000000000075f1c _kDartSnapshotText+0x3df1c',
  '',
].join('\n');

class _WithCause implements Exception {
  _WithCause(this.cause);

  final Object cause;

  @override
  String toString() => 'with a cause';
}

// an Error with the stack the test asks for, like the one Dart keeps when it throws
class _Thrown extends Error {
  _Thrown(this._text);

  final String _text;

  @override
  StackTrace get stackTrace => StackTrace.fromString(_text);

  @override
  String toString() => 'the cause';
}

void main() {
  final net = FakeTransport();
  setUp(net.sent.clear);

  Future<Map<String, Object?>> send(Object error, String stack, {FitaOptions? options}) async {
    final dir = Directory.systemTemp.createTempSync('fita-images-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final c = Client(device: FakeDevice(dir), transport: net);
    expect(
      await c.init('fita_br_pub_test1234567890', options ?? const FitaOptions(host: 'http://127.0.0.1:9')),
      isTrue,
    );
    c.captureError(error, StackTrace.fromString(stack), null);
    expect(await c.close(const Duration(seconds: 10)), isTrue);
    return net.errors.single;
  }

  Object? imagesOf(Map<String, Object?> event) => (event['debug_meta'] as Map?)?['images'];

  test('a stack of addresses carries the image from the header', () async {
    final event = await send(StateError('gateway'), _stack());
    expect(imagesOf(event), [
      {'type': 'elf', 'code_id': _build, 'image_addr': '0x7523ef37f000'},
    ]);
    final value = ((event['exception']! as Map)['values'] as List).last as Map;
    final frames = (value['stacktrace'] as Map)['frames'] as List;
    expect([for (final f in frames) (f as Map)['instruction_addr']], ['0x00007523ef3f4f1c', '0x00007523ef3ebdd8']);
  });

  test('without a stack in captureError, the SDK\'s own line leaves the top of the stack of addresses', () {
    final lines = _stack().split('\n');
    final rest = withoutCaller(StackTrace.fromString(_stack()));
    expect([for (final f in frames(rest)) f['instruction_addr']], ['0x00007523ef3f4f1c']);
    expect(images(rest), hasLength(1), reason: 'the header stays');
    expect('$rest'.split('\n'), [...lines]..removeAt(6));
    // with file and line, it is removed by the package's name
    final named = StackTrace.fromString('#0      charge (package:shop/main.dart:10:3)');
    expect(withoutCaller(named), same(named));
  });

  test('the cause\'s image, when it is the same one, is not repeated; another one goes in', () async {
    final same = await send(_WithCause(_Thrown(_stack())), _stack());
    expect(imagesOf(same), hasLength(1));
    net.sent.clear();
    final other = 'ab' * 16;
    final two = await send(_WithCause(_Thrown(_stack(build: other, base: '7000'))), _stack());
    expect([for (final i in imagesOf(two)! as List) (i as Map)['code_id']], unorderedEquals([_build, other]));
  });

  test('the part loaded later (deferred) has its own image', () async {
    final event = await send(
      StateError('x'),
      'os: android arch: arm64 comp: yes sim: no\n'
      "build_id: '$_build'\n"
      'isolate_dso_base: 7a0000, vm_dso_base: 7a0000\n'
      "loading_unit: 2, build_id: '${'cd' * 16}', dso_base: 7b0000, instructions: 7b1000\n"
      '    #00 abs 00000000007b2000 unit 2 virt 0000000000002000 _kDartIsolateSnapshotInstructions+0x1000\n',
    );
    expect(imagesOf(event), [
      {'type': 'elf', 'code_id': _build, 'image_addr': '0x7a0000'},
      {'type': 'elf', 'code_id': 'cd' * 16, 'image_addr': '0x7b0000'},
    ]);
  });

  test('on iOS and macOS, the image is a Mach-O, found by the UUID', () async {
    final event = await send(StateError('x'), _stack(os: 'ios'));
    expect(imagesOf(event), [
      {'type': 'macho', 'debug_id': '9114bd0c-58f5-7aeb-ca84-2f5a3bfcbb40', 'image_addr': '0x7523ef37f000'},
    ]);
  });

  test('without the header, the build_id or an address, no debug_meta goes out', () async {
    for (final stack in ['#0      charge (package:shop/main.dart:10:3)', _stack(build: null), _stack(base: '0')]) {
      net.sent.clear();
      expect(await send(StateError('x'), stack), isNot(contains('debug_meta')));
    }
  });

  test('the image\'s id does not go through redaction, and the rest of debug_meta does', () async {
    // the start of the UUID is 16 digits that pass Luhn, like a card
    const digits = '4111111111111111abcdabcdefabcdef';
    final event = await send(
      StateError('x'),
      _stack(os: 'ios', build: digits),
      options: FitaOptions(
        host: 'http://127.0.0.1:9',
        beforeSend: (item) {
          final meta = item.data['debug_meta'];
          if (meta is Map) {
            ((meta['images']! as List).first as Map)['code_file'] = '/4111111111111111/App';
            (meta['images']! as List).add(<String, Object?>{'type': 'elf', 'code_id': 'cpf 529.982.247-25'});
          }
          return item;
        },
      ),
    );
    final list = imagesOf(event)! as List;
    expect((list.first as Map)['debug_id'], '41111111-1111-1111-abcd-abcdefabcdef');
    expect((list.first as Map)['code_file'], '/[redacted]/App');
    expect((list.last as Map)['code_id'], 'cpf [redacted]');
  });
}
