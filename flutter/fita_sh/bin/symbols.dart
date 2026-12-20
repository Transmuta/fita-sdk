// dart run fita_sh:symbols <the --split-debug-info folder>
//
// Sends Fita the symbols of the build, so that an error's stack arrives with the file and the line. See
// lib/src/symbols.dart.

import 'dart:io';

import 'package:fita_sh/src/symbols.dart';

Future<void> main(List<String> args) async {
  exitCode = await SymbolsCommand().run(args);
}
