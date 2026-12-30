// The native side: what only the platform can do. It draws the blocks and makes the file of the picture, on a thread of
// its own, and says how the device is.

import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'events.dart';

/// The pixels of a piece that the app shows, which go over the block `index`.
typedef Piece = ({int index, int width, int height, Uint8List pixels});

/// What came of a drawing.
class Drawn {
  /// What came of it.
  const Drawn({this.picture, this.isCalm = false, this.isHot = false, this.workMs = 0});

  /// The picture, or `null` when it is like the last one, or when it could not be made.
  final Picture? picture;

  /// Whether the battery saver is on, or the device is warm.
  final bool isCalm;

  /// Whether the device is hot.
  final bool isHot;

  /// What it took, in ms of the processor.
  final double workMs;
}

/// The device, for the recording.
abstract interface class ScreenDevice {
  /// Draws [blocks] (for each, the four sides in pixels of the picture, the colour and 1 for round corners), in this
  /// order, in a picture of this size. With [always], also when it is like the last one. A window protected from
  /// screenshots, which only Android has, is one dark block, whatever is in it.
  Future<Drawn> draw(int width, int height, Int32List blocks, List<Piece> pieces, {required bool always});

  /// Whether the app's window is protected from screenshots. When it can't be told, it is.
  Future<bool> isSecret();

  /// Whether the device is on Wi-Fi, or on a cable. When it can't be told, it is not.
  Future<bool> isOnWifi();
}

/// The real one, through the plugin's channel.
class ChannelScreen implements ScreenDevice {
  /// The real one.
  const ChannelScreen();

  static const _channel = MethodChannel('sh.fita/flutter_replay');

  @override
  Future<Drawn> draw(int width, int height, Int32List blocks, List<Piece> pieces, {required bool always}) async {
    final answer = await _channel.invokeMapMethod<String, Object?>('draw', {
      'width': width,
      'height': height,
      'blocks': blocks,
      'always': always,
      'pieces': [
        for (final p in pieces) {'index': p.index, 'width': p.width, 'height': p.height, 'pixels': p.pixels},
      ],
    });
    final picture = answer?['picture'];
    final ms = answer?['ms'];
    return Drawn(
      picture: picture is Uint8List && picture.isNotEmpty ? Picture(picture) : null,
      isCalm: answer?['calm'] == true,
      isHot: answer?['hot'] == true,
      workMs: ms is double ? ms : 0,
    );
  }

  @override
  Future<bool> isSecret() async => await _ask('secret') ?? true;

  @override
  Future<bool> isOnWifi() async => await _ask('wifi') ?? false;

  static Future<bool?> _ask(String what) async {
    try {
      return await _channel.invokeMethod<bool>(what);
    } catch (_) {
      return null;
    }
  }
}
