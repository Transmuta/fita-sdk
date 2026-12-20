// Who is in the app, on which screen, and the variants the user saw: what every log, error and crash carries.

import 'config.dart';
import 'device.dart';
import 'safe.dart';
import 'text.dart';

/// The user from `identify`. The email and the company are only for the flags.
typedef Person = ({String id, String? email, String? company});

/// The app's scope. At each change, the native part is told: at the moment of a crash, it has no way to ask.
class Scope {
  /// Without a user, without a screen and without variants.
  Scope(this._config, this._device);

  final Config _config;
  final Device _device;
  final Map<String, String> _seen = {};
  Person? _person;
  String? _screen;

  /// The path of the screen, the same in the mobile SDKs: the slash in front, as on the web, and the name as the app
  /// wrote it (the route `/checkout` stays as it is; `checkout`, from the screen call, becomes `/checkout`).
  static String path(String name) {
    final text = cut(name, 1000);
    return text.startsWith('/') ? text : '/$text';
  }

  /// The user, or `null` before `identify`.
  Person? get person => _person;

  /// The path of the current screen, or `null`.
  String? get screen => _screen;

  /// Says who the user is. `true` if it was another one, or nobody.
  bool identify(Person person) {
    final another = _person?.id != person.id;
    _person = person;
    if (another) _share();
    return another;
  }

  /// The current screen, already as a path.
  void show(String path) {
    final moved = _screen != path;
    _screen = path;
    if (moved) _share();
  }

  /// The user saw the [variant] of this [flag].
  void see(String flag, String variant) {
    final changed = _seen[flag] != variant;
    _seen[flag] = variant;
    if (changed) _share();
  }

  /// The variant of each flag seen, as `flag.<name>`.
  Map<String, Object?> get flags => {for (final e in _seen.entries) 'flag.${e.key}': e.value};

  // the native part is only for crashes: if it fails, the rest carries on
  void _share() => attempt(() => _device.scope(_person?.id, Map.of(_seen), _screen), null);

  /// The error's `tags`: the service, the variants and the screen.
  Map<String, Object?> get tags => {'service': _config.service, ...flags, 'screen': ?_screen};
}
