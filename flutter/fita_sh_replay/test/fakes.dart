// The tests' fake SDK and fake device.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fita_sh/bridge.dart';
import 'package:fita_sh_replay/src/averages.dart';
import 'package:fita_sh_replay/src/camera.dart';
import 'package:fita_sh_replay/src/events.dart';
import 'package:fita_sh_replay/src/reader.dart';
import 'package:fita_sh_replay/src/scene.dart';
import 'package:fita_sh_replay/src/screen_device.dart';
import 'package:flutter_test/flutter_test.dart';

const t0 = 1798459200000;

Map<String, Object?>? contract() {
  final file = File('../../contract/device_replay.json');
  if (file.existsSync()) return jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  if (Platform.environment['FITA_CONTRACT'] == 'required') fail('no ${file.path}, and FITA_CONTRACT=required');
  return null;
}

List<Map<String, Object?>> listOf(Object? value) => (value! as List<Object?>).cast<Map<String, Object?>>();

/// What the recording asks of the SDK.
class FakeLink implements ReplayLink {
  final sent = <Map<String, Object?>>[];
  final warned = <String>[];
  int time = t0;

  @override
  Map<Object?, Object?> saved = const {};

  @override
  void save(Map<String, Object?> state) => saved = state;

  @override
  void send(List<int> chunk) => sent.add(jsonDecode(utf8.decode(gzip.decode(chunk))) as Map<String, Object?>);

  @override
  String get personId => '';

  @override
  String get env => 'production';

  @override
  String get os => 'Android'; // or iOS, or iPadOS: only the SDK knows

  @override
  int get now => time;

  @override
  void warn(String topic, String message) => warned.add(topic);
}

/// A device that keeps what it was asked to draw.
class FakeScreen implements ScreenDevice {
  final drawn = <({int width, int height, Int32List blocks, List<Piece> pieces, bool always})>[];
  Drawn answer = Drawn(picture: pictureOf('AAAA'));
  Completer<void>? holds;
  bool secret = false;
  bool fails = false;

  @override
  Future<Drawn> draw(int width, int height, Int32List blocks, List<Piece> pieces, {required bool always}) async {
    drawn.add((width: width, height: height, blocks: blocks, pieces: pieces, always: always));
    await holds?.future;
    if (fails) throw StateError('no memory');
    return answer;
  }

  @override
  Future<bool> isSecret() async => secret;

  @override
  Future<bool> isOnWifi() async => true;
}

Picture pictureOf(String base64) => Picture(base64Decode(base64));

List<Map<String, Object?>> eventsOf(Map<String, Object?> chunk) => listOf(chunk['events']);

/// What each event of a chunk is.
List<String> kindsOf(Map<String, Object?> chunk) => [
  for (final e in eventsOf(chunk))
    switch (e['type']) {
      4 => 'size',
      2 => 'page',
      3 => 'frame',
      _ => ((e['data']! as Map)['payload'] as Map)['kind'] as String,
    },
];

/// Reads what is on the test's screen.
Scene readScreen(WidgetTester tester, [Averages? averages]) =>
    Reader(averages ?? Averages(() {})).read(tester.binding.renderViews.first);

/// All that leaves the device of what is on the screen: the drawing, and where a touch would be told.
String leaves(WidgetTester tester) {
  final scene = readScreen(tester);
  final touches = StringBuffer();
  for (var y = 2.0; y < scene.screen.height; y += 6) {
    for (var x = 2.0; x < scene.screen.width; x += 6) {
      touches.write(scene.mayTell(x, y) ? '1' : '0');
    }
  }
  return '${drawingOf(scene.blocks, 1).join(',')} $touches';
}
