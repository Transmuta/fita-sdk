// The events of a recording (`events` in contract/device_replay.json), which Fita only takes to the letter: a page with a
// single image, that image being replaced, and what happened. Nothing else can be said here.

import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:isolate';
import 'dart:typed_data';

import 'cpu.dart';

/// Something of the recording, as JSON.
typedef Event = Map<String, Object?>;

/// A picture, in the bytes of its file.
class Picture {
  /// Of a WebP or a JPEG.
  const Picture(this.bytes);

  /// The file.
  final Uint8List bytes;

  /// As a `data:` address.
  String toJson() => 'data:image/${bytes.first == 0xff ? 'jpeg' : 'webp'};base64,${base64Encode(bytes)}';
}

const _image = 6;

/// The size of the screen, in points.
Event sizeEvent(int at, int width, int height) =>
    _event(4, at, {'href': 'about:blank', 'width': width, 'height': height});

/// The page, with the picture in it.
Event snapshotEvent(int at, Picture picture) {
  final image = _element(_image, 'img', {
    'src': picture,
    'style': 'display:block;width:100vw;height:100vh;object-fit:contain',
  });
  final html = _element(3, 'html', const {}, [
    _element(4, 'head', const {}),
    _element(5, 'body', {'style': 'margin:0;overflow:hidden;background:#000'}, [image]),
  ]);
  return _event(2, at, {
    'node': {
      'type': 0,
      'id': 1,
      'childNodes': [
        {'type': 1, 'id': 2, 'name': 'html', 'publicId': '', 'systemId': ''},
        html,
      ],
    },
    'initialOffset': {'left': 0, 'top': 0},
  });
}

/// The next picture.
Event frameEvent(int at, Picture picture) => _event(3, at, {
  'source': 0,
  'texts': const <Object?>[],
  'attributes': [
    {
      'id': _image,
      'attributes': {'src': picture},
    },
  ],
  'removes': const <Object?>[],
  'adds': const <Object?>[],
});

/// The screen that appeared.
Event screenEvent(int at, String path) => _fact(at, {'kind': 'nav', 'path': path});

/// A touch. [times]: how many in the same place, from the third on.
Event touchEvent(int at, int x, int y, int width, int height, int times) => _fact(at, {
  'kind': times < 3 ? 'click' : 'rage',
  'x': x,
  'y': y,
  'pw': width,
  'ph': height,
  'vw': width,
  'vh': height,
  if (times >= 3) 'n': times,
});

/// An error.
Event errorEvent(int at, String message, String where) =>
    _fact(at, {'kind': 'error', 'message': message, 'where': where});

Event _fact(int at, Map<String, Object?> payload) => _event(5, at, {'tag': 'fita', 'payload': payload});

Event _event(int type, int at, Map<String, Object?> data) => {'type': type, 'timestamp': at, 'data': data};

Map<String, Object?> _element(
  int id,
  String tag,
  Map<String, Object?> attributes, [
  List<Object?> children = const [],
]) => {'type': 2, 'id': id, 'tagName': tag, 'attributes': attributes, 'childNodes': children};

/// The [chunk] as it is sent: JSON, in gzip.
List<int> packNow(Map<String, Object?> chunk) => gzip.encode(JsonUtf8Encoder().convert(chunk));

/// The same, away from the thread that draws the app: a full chunk takes about half of a frame at 120 Hz.
/// With the time of processor it took, in ms.
Future<({List<int> body, double ms})> pack(Map<String, Object?> chunk) => Isolate.run(() {
  final from = cpu();
  final body = packNow(chunk);
  return (body: body, ms: cpu() - from);
}, debugName: 'fita-replay');
