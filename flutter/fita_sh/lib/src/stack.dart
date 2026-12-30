// An error's stack in Sentry's format: the frames and, in a stack of addresses, the images of the compiled code.
//
// It goes from the oldest frame to the newest, and the last one is where it broke (the opposite of Dart's order).
// Dart's stack only has the function, the file, the line and the column: no variables and no source code. In an app
// built with `--split-debug-info`, it only has addresses, and it is by the image (the build id) that Fita finds the
// `.symbols`.

import 'dart:convert';

import 'safe.dart';

/// The cap on a stack's frames (the ones closest to the error).
const maxFrames = 50;

// "#0      Foo.bar (package:shop/main.dart:10:3)" and "#1      main.<anonymous closure> (file:///x.dart:5)"
final _frame = RegExp(r'^#\d+\s+(.+?) \((.+?)\)$');
final _location = RegExp(r'^(.*?)(?::(\d+))?(?::(\d+))?$');
// the AOT stack with --dwarf-stack-traces (--split-debug-info): "#00 abs 0000007a8c4d3e7b virt ..."
final _addressFrame = RegExp(r'^#\d+\s+abs\s+([0-9a-f]+)(?:\s+virt\s+([0-9a-f]+))?(?:\s+(.*))?$');

// the lines, without the spaces at the ends; none, if the app's StackTrace throws when turned into text
List<String> _lines(StackTrace? stack) => [
  for (final line in const LineSplitter().convert(attempt(() => stack?.toString() ?? '', ''))) line.trim(),
];

/// The stack's frames, from the oldest to the newest, with at most the [maxFrames] closest to the error. The SDK's
/// own, at the top, are left out (`captureError` is not where the error happened).
List<Map<String, Object?>> frames(StackTrace? stack) {
  final out = <Map<String, Object?>>[];
  for (final line in _lines(stack)) {
    if (out.length >= maxFrames) break;
    final named = _frame.firstMatch(line);
    if (named != null) {
      final file = _location.firstMatch(named[2]!)!;
      if (out.isEmpty && file[1]!.startsWith('package:fita_sh/')) continue;
      out.add(_namedFrame(named[1]!, file));
      continue;
    }
    final address = _addressFrame.firstMatch(line);
    if (address != null) {
      out.add({'instruction_addr': '0x${address[1]}', 'function': '<compiled>', 'in_app': true, 'platform': 'native'});
    }
  }
  return out.reversed.toList();
}

// the cap of a stack that goes as a field: a log with more than 8 KB is not accepted with the public key
const _maxLines = 30;
final _path = RegExp(r'\(file://\S*/');

/// The stack as text, for an error in a field, or `null` without one. One of addresses is left out: nothing translates
/// it outside an error of its own.
String? stackText(StackTrace? stack) {
  final lines = [
    for (final line in _lines(stack))
      if (_frame.hasMatch(line)) line.replaceFirst(_path, '('),
  ];
  return lines.isEmpty ? null : lines.take(_maxLines).join('\n');
}

Map<String, Object?> _namedFrame(String function, RegExpMatch location) {
  final file = location[1]!;
  final module = _module(file);
  final lineno = int.tryParse(location[2] ?? '') ?? 0;
  final colno = int.tryParse(location[3] ?? '') ?? 0;
  return {
    'filename': _filename(file),
    'function': function,
    'module': ?module,
    if (lineno > 0) 'lineno': lineno,
    if (colno > 0) 'colno': colno,
    'in_app': _inApp(file),
    'platform': 'dart',
  };
}

bool _inApp(String file) =>
    !(file.startsWith('dart:') ||
        file.startsWith('package:flutter/') ||
        file.startsWith('package:fita_sh/') ||
        file.startsWith('package:fita_sh_'));

String? _module(String file) {
  final slash = file.indexOf('/');
  if (file.startsWith('package:')) return slash > 8 ? file.substring(8, slash) : null;
  if (file.startsWith('dart:')) return slash > 0 ? file.substring(0, slash) : file;
  return null;
}

// the path on the machine that compiled it does not go out: only the file's name
String _filename(String file) {
  if (file.startsWith('package:') || file.startsWith('dart:')) return file;
  final path = file.startsWith('file://') ? Uri.tryParse(file)?.path ?? file : file;
  return path.substring(path.lastIndexOf('/') + 1);
}

// the header of the stack of addresses, before the "#00 abs" lines: the system, the build id and where the
// compiled code starts in memory. What was loaded later (deferred) comes on a line of its own.
final _os = RegExp(r'^os: (\w+)');
final _buildId = RegExp("build_id: '([0-9a-f]+)'");
final _dsoBase = RegExp(r'\b(?:isolate_)?dso_base: ([0-9a-f]+)');
final _zeros = RegExp(r'^0+$');
final _uuidParts = RegExp(r'^(.{8})(.{4})(.{4})(.{4})(.{12})$');

/// The images of the compiled code of [stack], in the format of Sentry's `debug_meta.images`: it is by the build id
/// that Fita finds the `.symbols` of `--split-debug-info`. Empty for a stack with file and line.
List<Map<String, Object?>> images(StackTrace? stack) {
  final out = <Map<String, Object?>>[];
  var apple = false;
  String? pending;
  for (final line in _lines(stack)) {
    if (line.startsWith('#')) break;
    final os = _os.firstMatch(line)?[1];
    if (os != null) apple = os == 'ios' || os == 'macos';
    // the id comes on the same line as the address or on one before it
    final id = _buildId.firstMatch(line)?[1] ?? pending;
    final base = _dsoBase.firstMatch(line)?[1];
    if (base == null) {
      pending = id;
      continue;
    }
    pending = null;
    if (id == null || _zeros.hasMatch(base)) continue;
    final image = apple ? _machO(id) : {'type': 'elf', 'code_id': id};
    if (image != null) out.add({...image, 'image_addr': '0x$base'});
  }
  return out;
}

// a Mach-O is found by the UUID, which has 16 bytes
Map<String, Object?>? _machO(String id) {
  final uuid = _uuidParts.firstMatch(id);
  return uuid == null
      ? null
      : {
          'type': 'macho',
          'debug_id': uuid.groups(const [1, 2, 3, 4, 5]).join('-'),
        };
}

/// The stack of addresses without the first line, which is that of the `Fita.captureError` that took it: without the
/// functions' names, it is the only way for the top to be the app's code. A stack with file and line comes back as is.
StackTrace withoutCaller(StackTrace stack) {
  final lines = '$stack'.split('\n');
  final top = lines.indexWhere((l) => l.trimLeft().startsWith('#'));
  if (top < 0 || !_addressFrame.hasMatch(lines[top].trim())) return stack;
  return StackTrace.fromString((lines..removeAt(top)).join('\n'));
}
