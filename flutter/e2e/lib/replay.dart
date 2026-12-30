// The session recording on a real screen (e2e/flutter.sh replay, and flutter/scripts/replay-ios.sh). Every screen is opened with one secret and one answer,
// and then with others: if what is written or picked reached the picture in any way, the two pictures would not be the
// same. While something moves there is no second one to compare with, and each picture is searched for strokes as thin as
// a letter's, of which the real screen has thousands. The same two searches run on the real screen, where they have to
// find both.
//
// A stand-in for Fita runs inside the app. The pictures stay in the app's external folder, for the script to fetch.

// ignore_for_file: implementation_imports (the weight of each part is measured on the parts themselves)

// ignore_for_file: deprecated_member_use (Material in Flutter itself: the package that replaces it is too new)

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:fita_sh/fita_sh.dart';
import 'package:fita_sh_replay/fita_sh_replay.dart';
import 'package:fita_sh_replay/src/averages.dart';
import 'package:fita_sh_replay/src/camera.dart';
import 'package:fita_sh_replay/src/events.dart';
import 'package:fita_sh_replay/src/reader.dart';
import 'package:fita_sh_replay/src/scene.dart';
import 'package:fita_sh_replay/src/screen_device.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

// the same digits in another order, in each half: in the iPhone's font they are not all of the same width
const _secrets = ['47119034', '17414309'];
// past the longest the SDK waits between two pictures, which it does while they cost much: in debug, and on an emulator while
// something moves
const _look = Duration(milliseconds: 6500);
const _move = Duration(seconds: 8);
const _channel = MethodChannel('scenario');
final _isIOS = defaultTargetPlatform == TargetPlatform.iOS;

typedef Expect = void Function(String what, bool condition);

/// Fita, inside the app: it asks for the whole recording, and keeps what arrives.
class ReplayFita {
  ReplayFita._(this._server);

  final HttpServer _server;
  final chunks = <Map<String, Object?>>[];

  String get host => 'http://127.0.0.1:${_server.port}';

  static Future<ReplayFita> open() async {
    final fita = ReplayFita._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    fita._server.listen((request) => unawaited(fita._answer(request)));
    return fita;
  }

  Future<void> _answer(HttpRequest request) async {
    final raw = await request.fold(BytesBuilder(), (all, part) => all..add(part));
    if (request.uri.path == '/v1/replay') {
      chunks.add(jsonDecode(utf8.decode(gzip.decode(raw.takeBytes()))) as Map<String, Object?>);
    }
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      request.uri.path == '/v1/app'
          ? '{"traces":{"sample_rate":0},"replay":{"enabled":true,"sample_rate":1,"on_error":1}}'
          : '{}',
    );
    await request.response.close();
  }
}

final _navigator = GlobalKey<NavigatorState>();
final _whole = GlobalKey();
final _here = ValueNotifier<Widget>(const SizedBox());
final _payKey = GlobalKey();
final _scroll = ScrollController();
final _focus = FocusNode();
final _moved = ValueNotifier<double>(0);

/// The app of this step.
class ReplayApp extends StatelessWidget {
  const ReplayApp({super.key});

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    key: _whole,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      navigatorKey: _navigator,
      home: ValueListenableBuilder(valueListenable: _here, builder: (_, screen, _) => screen),
    ),
  );
}

// ----- the screens -----

Widget _shop(String secret) => Scaffold(
  key: ValueKey('shop $secret'),
  appBar: AppBar(title: const Text('Café & Cia'), backgroundColor: const Color(0xffe8f0fe)),
  body: ListView(
    controller: _scroll,
    padding: const EdgeInsets.all(16),
    children: [
      Text('Account $secret', style: const TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
      const SizedBox(height: 8),
      Text.rich(
        TextSpan(
          text: 'Balance ',
          children: [
            TextSpan(
              text: secret,
              style: const TextStyle(color: Colors.red),
            ),
          ],
        ),
      ),
      TextField(
        focusNode: _focus,
        controller: TextEditingController(text: secret),
        decoration: const InputDecoration(labelText: 'Card'),
      ),
      const SizedBox(height: 8),
      Center(child: Text(secret.substring(0, 4))),
      FilledButton(key: _payKey, onPressed: () {}, child: const Text('Pay')),
      for (var i = 0; i < 40; i++)
        ListTile(
          leading: const Icon(Icons.coffee, color: Color(0xff795548)),
          title: Text('Order $i of $secret'),
          subtitle: Text('Paid with $secret'),
          trailing: Text(secret.substring(4)),
        ),
    ],
  ),
  bottomNavigationBar: BottomNavigationBar(
    items: const [
      BottomNavigationBarItem(icon: Icon(Icons.home), label: 'Home'),
      BottomNavigationBarItem(icon: Icon(Icons.person), label: 'Me'),
    ],
  ),
);

Widget _picked(int it) => Scaffold(
  key: ValueKey('picked $it'),
  body: SafeArea(
    child: ListView(
      children: [
        CheckboxListTile(value: it == 0, onChanged: (_) {}, title: const Text('I am a smoker')),
        SwitchListTile(value: it == 0, onChanged: (_) {}, title: const Text('Insurance')),
        RadioGroup<int>(
          groupValue: it,
          onChanged: (_) {},
          child: Column(
            children: [for (var i = 0; i < 2; i++) RadioListTile<int>(value: i, title: Text('Answer $i'))],
          ),
        ),
        Wrap(
          children: [
            for (var i = 0; i < 2; i++)
              ChoiceChip(label: Text('Size $i'), selected: it == i, showCheckmark: false, onSelected: (_) {}),
          ],
        ),
        SegmentedButton<int>(
          segments: [for (var i = 0; i < 2; i++) ButtonSegment(value: i, label: Text('Plan $i'))],
          selected: {it},
          onSelectionChanged: (_) {},
        ),
        Slider(value: it == 0 ? 0.2 : 0.8, onChanged: (_) {}),
        CupertinoSlider(value: it == 0 ? 0.2 : 0.8, onChanged: (_) {}),
        for (var i = 0; i < 2; i++)
          ListTile(title: Text('Bank $i'), selected: it == i, selectedTileColor: Colors.amber, onTap: () {}),
        SizedBox(
          height: 120,
          child: CupertinoPicker(
            itemExtent: 32,
            scrollController: FixedExtentScrollController(initialItem: it * 3),
            onSelectedItemChanged: (_) {},
            children: [for (var i = 0; i < 8; i++) Text('$i kg')],
          ),
        ),
      ],
    ),
  ),
);

/// Two answers from side to side at the bottom, where tabs would be: in a row that only has colours to say which one it
/// is, and in one that says it as well.
Widget _asked(int it) => Scaffold(
  key: ValueKey('asked $it'),
  body: SafeArea(
    child: Column(
      children: [
        const Text('Do you smoke?', style: TextStyle(fontSize: 24)),
        const Spacer(),
        for (final isSaid in [false, true])
          Row(
            children: [
              for (final (i, text) in ['Yes', 'No'].indexed)
                Expanded(
                  child: Semantics(
                    selected: isSaid ? it == i : null,
                    child: GestureDetector(
                      onTap: () {},
                      child: Container(
                        height: 56,
                        alignment: Alignment.center,
                        color: it == i ? Colors.green : Colors.white,
                        child: Text(text),
                      ),
                    ),
                  ),
                ),
            ],
          ),
      ],
    ),
  ),
);

Widget _kinds(String secret) => Scaffold(
  key: ValueKey('kinds $secret'),
  body: SafeArea(
    child: Column(
      children: [
        CustomPaint(size: const Size(300, 60), painter: _Written(secret)),
        const SizedBox(height: 8),
        SizedBox(width: 300, height: 80, child: _Card(secret)),
        const SizedBox(height: 8),
        // a view of the system's own, with the secret in it
        SizedBox(
          width: 300,
          height: 80,
          child: _isIOS
              ? UiKitView(viewType: 'secret', creationParams: secret, creationParamsCodec: const StandardMessageCodec())
              : AndroidView(
                  viewType: 'secret',
                  creationParams: secret,
                  creationParamsCodec: const StandardMessageCodec(),
                ),
        ),
        SelectableText(secret, style: const TextStyle(fontSize: 22)),
        CupertinoTextField(controller: TextEditingController(text: secret), obscureText: true),
        FitaCover(
          child: Container(height: 60, color: secret == _secrets[0] ? Colors.red : Colors.green, child: Text(secret)),
        ),
        ValueListenableBuilder(
          valueListenable: _moved,
          builder: (_, t, child) => Transform.translate(
            offset: Offset(sin(t / 150) * 100, 40),
            child: Transform.rotate(
              angle: t / 600,
              child: Opacity(opacity: 0.5 + cos(t / 300) / 2, child: child),
            ),
          ),
          child: Text(secret, style: const TextStyle(fontSize: 32)),
        ),
      ],
    ),
  ),
);

Widget _keypad(String secret) => Scaffold(
  key: ValueKey('keypad $secret'),
  body: SafeArea(
    child: Column(
      children: [
        Text(secret, style: const TextStyle(fontSize: 32)),
        for (final row in ['123', '456', '789', '*0#'])
          Row(
            children: [
              for (final key in row.split(''))
                Expanded(
                  child: SizedBox(
                    height: 90,
                    child: TextButton(
                      onPressed: () {},
                      child: Text(key, style: const TextStyle(fontSize: 28)),
                    ),
                  ),
                ),
            ],
          ),
      ],
    ),
  ),
);

Widget _shown(String secret) => Scaffold(
  key: ValueKey('shown $secret'),
  body: SafeArea(
    child: Stack(
      children: [
        Column(
          children: [
            FitaShow(
              child: Container(
                height: 200,
                color: const Color(0xffdbeafe),
                child: Column(
                  children: [
                    const Text(
                      'Today: two coffees for the price of one, at every shop',
                      style: TextStyle(fontSize: 24),
                    ),
                    Material(
                      child: TextField(controller: TextEditingController(text: secret)),
                    ),
                    FitaCover(child: Text(secret, style: const TextStyle(fontSize: 24))),
                  ],
                ),
              ),
            ),
          ],
        ),
        ValueListenableBuilder(
          valueListenable: _moved,
          builder: (_, t, child) => Positioned(left: 40, top: 320 - (t % 1000) / 1000 * 300, child: child!),
          child: Text(secret, style: const TextStyle(fontSize: 32)),
        ),
      ],
    ),
  ),
);

class _Written extends CustomPainter {
  _Written(this.text);

  final String text;

  @override
  void paint(Canvas canvas, Size size) {
    TextPainter(
        text: TextSpan(
          text: text,
          style: const TextStyle(fontSize: 40, color: Colors.black),
        ),
        textDirection: TextDirection.ltr,
      )
      ..layout()
      ..paint(canvas, Offset.zero);
  }

  @override
  bool shouldRepaint(_Written old) => old.text != text;
}

/// An image with the secret in it: the photo of a card.
class _Card extends StatelessWidget {
  const _Card(this.secret);

  final String secret;

  Future<ui.Image> _photo() {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..drawColor(const Color(0xffb91c1c), BlendMode.src);
    _Written(secret).paint(canvas, Size.zero);
    return recorder.endRecording().toImage(300, 80);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _photo(),
    builder: (_, photo) => RawImage(image: photo.data, fit: BoxFit.fill),
  );
}

// ----- the steps -----

class ReplaySteps {
  ReplaySteps(this._fita, this._expect, this._say);

  final ReplayFita _fita;
  final Expect _expect;
  final void Function(String line) _say;
  final _real = <String, _Pixels>{};
  final _when = <String, (int, int)>{};
  final _turns = <String, int>{};
  String _path = 'the start';
  bool _isOver = false;
  Offset _pay = Offset.zero;
  String _folder = '';

  // How long the recording waits for its turn, which is the last one of the device: without it there are no pictures.
  Future<void> _watchTurns() async {
    const channel = MethodChannel('sh.fita/flutter_replay');
    while (!_isOver) {
      final path = _path, watch = Stopwatch()..start();
      await channel.invokeMethod<bool>('wifi');
      _turns[path] = max(_turns[path] ?? 0, watch.elapsedMilliseconds);
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  Future<void> run() async {
    if (_isIOS) unawaited(_watchTurns());
    _folder = (await _channel.invokeMethod<String>('folder'))!;
    await Future<void>.delayed(const Duration(seconds: 2));
    await _still(0, 'a');
    await _still(1, 'b');
    await _moving(_secrets[0]);
    // the queue rests between two chunks
    for (var n = -1; n != _fita.chunks.length;) {
      n = _fita.chunks.length;
      await Future<void>.delayed(const Duration(seconds: 8));
    }
    _isOver = true;
    await _weigh();
    _expect('close(20000): true', await Fita.close(const Duration(seconds: 20)));
    await Future<void>.delayed(const Duration(seconds: 1));
    await _check();
  }

  Future<void> _still(int it, String side) async {
    final secret = _secrets[it];
    await _open(_shop(secret));
    await _lookAt('shop-$side');
    if (side == 'a') _pay = await _tap(_payKey);
    final context = _navigator.currentContext!;
    unawaited(
      showDialog<void>(
        context: context,
        builder: (_) => AlertDialog(
          title: Text('Pay $secret?'),
          content: Text(secret),
          actions: [TextButton(onPressed: () {}, child: Text(secret.substring(4)))],
        ),
      ),
    );
    await _lookAt('dialog-$side');
    _navigator.currentState!.pop();
    unawaited(
      showMenu<int>(
        context: context,
        position: const RelativeRect.fromLTRB(100, 200, 100, 200),
        items: [
          for (final t in ['Copy $secret', secret]) PopupMenuItem(child: Text(t)),
        ],
      ),
    );
    await _lookAt('menu-$side');
    _navigator.currentState!.pop();
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        builder: (_) => SizedBox(height: 200, child: ListTile(title: Text(secret))),
      ),
    );
    await _lookAt('sheet-$side');
    _navigator.currentState!.pop();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    _focus.requestFocus();
    await _untilTheKeyboardIsUp();
    await _lookAt('keyboard-$side');
    _focus.unfocus();
    await Future<void>.delayed(const Duration(milliseconds: 600));

    await _open(_picked(it));
    await _lookAt('picked-$side');
    await _open(_asked(it));
    await _lookAt('asked-$side');
    await _open(_kinds(secret));
    await _lookAt('kinds-$side');
    await _open(_keypad(secret));
    _screen('keypad-$side');
    final digits = secret.substring(0, 4).split('');
    for (final digit in digits) {
      await _tapAt(_place(find: digit));
    }
    await _lookAt('keypad-$side');
    await _open(_shown(secret));
    await _lookAt('shown-$side');
    if (!_isIOS) {
      // only Android has windows protected from screenshots
      await _channel.invokeMethod<void>('secure', true);
      await _open(_shop(secret));
      await _lookAt('secure-$side');
      await _tap(_payKey);
      await _channel.invokeMethod<void>('secure', false);
    }
    await _open(_shop(secret));
    await _lookAt('pin-$side');
    await _tap(_payKey);
  }

  Future<void> _moving(String secret) async {
    await _open(_shop(secret));
    _screen('scrolling');
    unawaited(_scroll.animateTo(1500, duration: _move, curve: Curves.linear));
    await Future<void>.delayed(_move - const Duration(milliseconds: 100));
    _over('scrolling');
    for (final (name, screen) in [('animating', _kinds(secret)), ('shown-moving', _shown(secret))]) {
      await _open(screen);
      _screen(name);
      final watch = Stopwatch()..start();
      while (watch.elapsed < _move) {
        _moved.value = watch.elapsedMilliseconds.toDouble();
        await WidgetsBinding.instance.endOfFrame;
      }
      _over(name);
    }
    _moved.value = 0;
    // from one screen to the next, with Flutter's own transition between them; the one under them has nothing to show
    await _open(_shop(secret));
    _screen('changing');
    for (var i = 0; i < _move.inSeconds + 1; i++) {
      final next = i.isEven ? _shop(secret) : _kinds(secret);
      unawaited(_navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => next)));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      _navigator.currentState!.pop();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    await _open(_shop(secret));
    _screen('turning');
    for (final way in [DeviceOrientation.landscapeLeft, DeviceOrientation.portraitUp]) {
      await SystemChrome.setPreferredOrientations([way]);
      await Future<void>.delayed(_look);
    }
    _over('turning');
  }

  Future<void> _open(Widget screen) async {
    _here.value = screen;
    await Future<void>.delayed(const Duration(milliseconds: 400));
  }

  void _screen(String name) {
    Fita.screen(name);
    _path = name;
    _when.putIfAbsent(name, () => (DateTime.now().millisecondsSinceEpoch, 1 << 52));
  }

  void _over(String name) => _when[name] = (_when[name]!.$1, DateTime.now().millisecondsSinceEpoch);

  /// Of the same height for a second: the simulator takes several to load its first one, which rises in more than one step.
  Future<void> _untilTheKeyboardIsUp() async {
    double height() => WidgetsBinding.instance.platformDispatcher.views.first.viewInsets.bottom;
    var last = 0.0, still = 0;
    for (var i = 0; i < 300 && still < 10; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      still = height() > 0 && height() == last ? still + 1 : 0;
      last = height();
    }
    _expect('the keyboard is up', still >= 10);
  }

  /// Stays on the screen, and keeps how it really is.
  Future<void> _lookAt(String name) async {
    _screen(name);
    await Future<void>.delayed(_look);
    _over(name);
    final box = _whole.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await box.toImage(pixelRatio: 480 / box.size.width);
    await _keep('$name-real', image);
    _real[name] = await _Pixels.of(image);
  }

  static Offset _middle(RenderBox box) => box.localToGlobal(box.size.center(Offset.zero));

  Future<Offset> _tap(GlobalKey key) async {
    final at = _middle(key.currentContext!.findRenderObject()! as RenderBox);
    await _tapAt(at);
    return at;
  }

  /// Where the key with this digit is.
  static Offset _place({required String find}) {
    Offset? at;
    void visit(Element e) {
      if (e.widget case Text(:final data) when data == find) at = _middle(e.renderObject! as RenderBox);
      e.visitChildren(visit);
    }

    _navigator.currentContext!.visitChildElements(visit);
    return at!;
  }

  // through the engine's own door, as a finger's
  int _pointer = 100;
  Future<void> _tapAt(Offset at) async {
    final view = WidgetsBinding.instance.platformDispatcher.views.first;
    final ratio = view.devicePixelRatio;
    _pointer++;
    for (final change in [ui.PointerChange.add, ui.PointerChange.down, ui.PointerChange.up, ui.PointerChange.remove]) {
      ui.PlatformDispatcher.instance.onPointerDataPacket!(
        ui.PointerDataPacket(
          data: [
            ui.PointerData(
              viewId: view.viewId,
              change: change,
              device: _pointer,
              physicalX: at.dx * ratio,
              physicalY: at.dy * ratio,
              timeStamp: Duration(microseconds: DateTime.now().microsecondsSinceEpoch),
            ),
          ],
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }

  // ----- what it weighs -----

  /// Each part of the work, on this device: on the thread that draws the app, and what would be if the rest were there.
  Future<void> _weigh() async {
    const kind = kReleaseMode ? 'release' : 'debug';
    final reader = Reader(Averages(() {}));
    const device = ChannelScreen();
    final view = RendererBinding.instance.renderViews.first;
    Uint8List? picture;
    for (final (name, screen) in [
      ('shop', _shop(_secrets[0])),
      ('picked', _picked(0)),
      ('kinds', _kinds(_secrets[0])),
    ]) {
      await _open(screen);
      await WidgetsBinding.instance.endOfFrame;
      final size = pictureSize(view.size, view.flutterView.devicePixelRatio);
      final times = <int>[];
      late Int32List blocks;
      for (var i = 0; i < 60; i++) {
        final watch = Stopwatch()..start();
        blocks = drawingOf(reader.read(view).blocks, size.width / view.size.width);
        times.add(watch.elapsedMicroseconds);
      }
      if (name == 'shop') {
        // by the names of Flutter's own classes, in this build
        final marks = reader.read(view).blocks.where((b) => b.kind == Kind.mark).length;
        _expect('the tab in front is marked ($marks)', marks == 1);
        final looks = <int>[];
        for (var i = 0; i < 30; i++) {
          final fresh = Reader(Averages(() {}));
          final watch = Stopwatch()..start();
          fresh.read(view);
          looks.add(watch.elapsedMicroseconds);
        }
        _say('weight ($kind, $name): the tree, when there are new things to select in it, ${_ms(looks)}');
      }
      final works = <double>[];
      final asks = <int>[];
      for (var i = 0; i < 20; i++) {
        final watch = Stopwatch()..start();
        final asked = device.draw(size.width, size.height, blocks, const [], always: true);
        asks.add(watch.elapsedMicroseconds);
        final drawn = await asked;
        works.add(drawn.workMs);
        picture = drawn.picture?.bytes ?? picture;
      }
      _say(
        'weight ($kind, $name, ${blocks.length ~/ 6} blocks): the tree ${_ms(times)}, asking for the drawing ${_ms(asks)}, '
        'on this thread; the drawing and the file ${(works..sort())[works.length ~/ 2].toStringAsFixed(1)} ms, on another; '
        '${picture?.length} bytes',
      );
    }
    final bytes = picture;
    _expect('the native side makes a picture', bytes != null);
    if (bytes == null) return;
    // a chunk of 10 s, with ten pictures, and one as large as they get
    for (final (name, size) in [('ten pictures', bytes.length), ('the largest chunk', 13 * 1024)]) {
      final random = Random(1);
      final one = Picture(
        Uint8List.fromList(List.generate(size, (i) => i < bytes.length ? bytes[i] : random.nextInt(256))),
      );
      final chunk = <String, Object?>{
        'events': [snapshotEvent(1, one), for (var i = 0; i < 9; i++) frameEvent(i, one)],
      };
      final here = <int>[];
      for (var i = 0; i < 20; i++) {
        final watch = Stopwatch()..start();
        packNow(chunk);
        here.add(watch.elapsedMicroseconds);
      }
      final sending = <int>[];
      final waiting = <int>[];
      for (var i = 0; i < 20; i++) {
        final watch = Stopwatch()..start();
        final packed = pack(chunk);
        sending.add(watch.elapsedMicroseconds);
        await packed;
        waiting.add(watch.elapsedMicroseconds);
      }
      _say(
        'weight ($kind, a chunk, $name): JSON and gzip ${_ms(here)} on this thread; in an isolate, ${_ms(sending)} of this '
        'thread, and ready after ${_ms(waiting)}',
      );
    }
  }

  static String _ms(List<int> micros) {
    final all = [...micros]..sort();
    String at(double part) => (all[((all.length - 1) * part).round()] / 1000).toStringAsFixed(2);
    return '${at(0.5)} ms (95%: ${at(0.95)})';
  }

  // ----- what arrived -----

  Future<void> _check() async {
    final pictures = <String, List<_Pixels>>{};
    final touches = <String, List<Map<String, Object?>>>{};
    final moments = <String, List<String>>{}; // ms after its screen came
    var largest = 0;
    for (final chunk in _fita.chunks) {
      final path = (chunk['path']! as String).substring(1);
      for (final event in (chunk['events']! as List<Object?>).cast<Map<String, Object?>>()) {
        final data = event['data']! as Map<String, Object?>;
        final src = RegExp('data:image/${_isIOS ? 'jpeg' : 'webp'};base64,([^"]+)').firstMatch(jsonEncode(data))?[1];
        final at = event['timestamp']! as int;
        final span = _when[path];
        if (src != null) {
          final isIn = span == null || (at >= span.$1 && at <= span.$2);
          if (span != null) (moments[path] ??= []).add('${at - span.$1}${isIn ? '' : ' (not in it)'}');
          if (!isIn) continue;
          final raw = base64Decode(src);
          largest = max(largest, raw.length);
          final image = (await (await ui.instantiateImageCodec(raw)).getNextFrame()).image;
          await _keep('$path-sent', image);
          (pictures[path] ??= []).add(await _Pixels.of(image));
        } else if (data['payload'] case {'kind': 'click' || 'rage'}) {
          (touches[path] ??= []).add(data['payload']! as Map<String, Object?>);
        }
      }
    }
    for (final MapEntry(key: path, value: at) in moments.entries) {
      _say('pictures of $path, in ms after it came: ${at.join(', ')}');
    }
    if (_turns.isNotEmpty) _say('the longest wait for a turn, in ms: $_turns');
    _expect('the largest picture has $largest bytes', largest > 0 && largest < 60000);
    for (final name in [
      'shop',
      'dialog',
      'menu',
      'sheet',
      'keyboard',
      'picked',
      'asked',
      'kinds',
      'keypad',
      if (!_isIOS) 'secure',
      'shown',
    ]) {
      final a = pictures['$name-a'], b = pictures['$name-b'];
      if (a == null || b == null) {
        _expect('$name: there are pictures', false);
        continue;
      }
      final other = a.last.different(b.last);
      _expect('$name: the same picture with the two secrets ($other points differ)', other == 0);
      final real = _real['$name-a']!.different(_real['$name-b']!);
      _expect('$name: the same search finds them on the real screen ($real points)', real > 50);
      if (const ['dialog', 'menu', 'sheet', 'keyboard'].contains(name)) {
        final over = a.last.different(pictures['shop-a']!.last);
        _expect('$name: it is there, over the shop ($over points)', over > 9000);
      }
      if (name == 'shown') continue;
      final sent = a.last.thin(0, 1), written = _real['$name-a']!.thin(0, 1);
      _expect(
        "$name: $sent strokes as thin as a letter's; the real screen has $written",
        sent * 50 <= max(written, 500),
      );
    }
    for (final name in ['scrolling', 'animating', 'changing', 'turning', 'shown-moving']) {
      final all = pictures[name] ?? const [];
      final from = name == 'shown-moving' ? 0.35 : 0.0;
      var worst = -1;
      for (final p in all) {
        final columns = p.columns(from, 1);
        // the straight edge of a page that slides is all in one column; what is written is in many
        final strokes = columns.values.where((of) => of < 30).fold(0, (n, of) => n + of);
        if (strokes <= worst) continue;
        worst = strokes;
        await _keep('$name-worst', await p.image());
        _say('strokes of a picture of $name, by column: $columns');
      }
      _expect(
        '$name: ${all.length} pictures, none with strokes (the worst has $worst)',
        all.length >= 2 && worst <= 60,
      );
    }
    final written = pictures['shown-a']?.last.thin(0.02, 0.25) ?? 0;
    _expect('shown: what the app chose to show can be read ($written strokes)', written > 200);
    _expect(
      'a screen that is never recorded left nothing',
      !pictures.keys.followedBy(touches.keys).any((p) => p.startsWith('pin')),
    );
    _expect(
      'a touch on the keypad, or on a protected window, is not told',
      !touches.keys.any((p) => p.startsWith('keypad') || p.startsWith('secure')),
    );
    final pay = touches['shop-a'] ?? const [];
    _expect(
      'the touch on the button is: $pay',
      pay.length == 1 && pay.single['x'] == _pay.dx.round() && pay.single['y'] == _pay.dy.round(),
    );
    // the clocks and the bytes of a picture have any four digits, by chance
    final said = jsonEncode(_fita.chunks).replaceAll(RegExp('data:image/[^"]+|"(timestamp|started_at)":[0-9]+'), '');
    _expect(
      'no secret is in any text of what left',
      !_secrets.any((s) => said.contains(s) || said.contains(s.substring(4))),
    );
  }

  Future<void> _keep(String name, ui.Image image) async {
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    await File('$_folder/$name.png').writeAsBytes(png!.buffer.asUint8List());
  }
}

class _Pixels {
  _Pixels(this.width, this.height, this.rgba);

  final int width;
  final int height;
  final Uint8List rgba;

  static Future<_Pixels> of(ui.Image image) async {
    final data = await image.toByteData();
    final out = _Pixels(image.width, image.height, data!.buffer.asUint8List());
    image.dispose();
    return out;
  }

  Future<ui.Image> image() {
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(rgba, width, height, ui.PixelFormat.rgba8888, done.complete);
    return done.future;
  }

  /// How many places are of another colour, each as thick as the stroke of a letter: a photo may be of the next shade, and
  /// its edge with what is around it changes with it.
  int different(_Pixels other) {
    if (width != other.width || height != other.height) return -1;
    bool isOther(int x, int y) {
      final at = (y * width + x) * 4;
      var sum = 0;
      for (var c = 0; c < 3; c++) {
        sum += (rgba[at + c] - other.rgba[at + c]).abs();
      }
      return sum > 120; // a letter is 300 away from what is behind it, or more
    }

    var n = 0;
    for (var y = 0; y < height - 1; y++) {
      for (var x = 0; x < width - 1; x++) {
        if (isOther(x, y) && isOther(x + 1, y) && isOther(x, y + 1) && isOther(x + 1, y + 1)) n++;
      }
    }
    return n;
  }

  /// How many times, along the rows, the light changes and is back within a few points: the strokes of letters.
  int thin(double from, double to) => columns(from, to).values.fold(0, (n, of) => n + of);

  /// The same, by the column they start in.
  Map<int, int> columns(double from, double to) {
    final found = <int, int>{};
    for (var y = (height * from).toInt(); y < (height * to).toInt(); y += 2) {
      int light(int x) {
        final at = (y * width + x) * 4;
        return (rgba[at] * 3 + rgba[at + 1] * 6 + rgba[at + 2]) ~/ 10;
      }

      for (var x = 1; x < width - 7; x++) {
        final before = light(x - 1);
        if ((light(x + 1) - before).abs() < 40) continue;
        for (var w = 2; w <= 7; w++) {
          if ((light(x + w) - before).abs() < 15) {
            found[x] = (found[x] ?? 0) + 1;
            x += w;
            break;
          }
        }
      }
    }
    return found;
  }
}
