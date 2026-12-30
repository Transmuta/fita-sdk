/// The session recording of Fita, for Flutter: a visit as a film of flat blocks. Start with [FitaReplay.install].
library;

import 'dart:async';

import 'package:fita_sh/bridge.dart';
import 'package:flutter/foundation.dart';

import 'src/screen_device.dart';
import 'src/session.dart';
import 'src/widgets.dart';

export 'src/widgets.dart' show FitaCover, FitaShow;

/// The session recording: pictures of the app's screens made only of flat blocks, with where the user touched, which
/// screens they went through and when an error happened.
///
/// ```dart
/// await Fita.init(
///   key: 'fita_br_pub_…',
///   appRunner: () {
///     FitaReplay.install();
///     runApp(const ShopApp());
///   },
/// );
/// ```
///
/// No text, no image and nothing typed is ever in a picture: the SDK draws the blocks by where each thing is, and does
/// not look at the screen. The app may show a piece of it ([FitaShow]); what is typed never shows. Whether it records,
/// and how much, is chosen in Fita, where it starts off.
abstract final class FitaReplay {
  static final List<String> _ignored = [];
  static Session? _session;
  static bool _isOff = false;

  /// Turns it on. Call it after `Fita.init`, or in its `appRunner`. `true` if it did; it never throws into the app. Only
  /// on Android and iOS: elsewhere, it returns `false` and nothing happens.
  static bool install() {
    if (_isOff || _session != null) return _session != null;
    if (kIsWeb || !const [TargetPlatform.android, TargetPlatform.iOS].contains(defaultTargetPlatform)) return false;
    try {
      final next = Session(debugScreen);
      final link = FitaBridge.onReplay(next);
      if (link == null) {
        _warn('FitaReplay.install did nothing: call it after Fita.init, and not in development.');
        return false;
      }
      next.start(link, _ignored);
      _session = next;
      return true;
    } catch (e) {
      _warn('the session recording did not turn on, the app carries on.');
      return false;
    }
  }

  /// Nothing is recorded from here on, whatever Fita says, until the app opens again.
  static void off() {
    _isOff = true;
    final session = _session;
    _session = null;
    if (session != null) unawaited(session.closed());
  }

  /// Screens never to record, besides the ones chosen in Fita, by their names there (`/checkout`, `/account/*`). Call it
  /// before [install].
  static void ignoreScreens(Iterable<String> names) => _ignored.addAll(names);

  static void _warn(String message) => Zone.root.print('[fita] $message');

  /// For the tests: the device.
  @visibleForTesting
  static ScreenDevice debugScreen = const ChannelScreen();

  /// For the tests: as when the app opens.
  @visibleForTesting
  static void debugReset() {
    _isOff = false;
    _session = null;
    _ignored.clear();
    debugScreen = const ChannelScreen();
  }
}
