// What Fita wants recorded (`settings` and `screens` in contract/device_replay.json). What cannot be read counts as off.

/// What Fita wants recorded.
class Wanted {
  Wanted._(Map<Object?, Object?> replay)
    : sampleRate = _rate(replay['sample_rate']),
      onError = _rate(replay['on_error']),
      _screens = patternsOf(replay['screens']),
      _ignored = patternsOf(replay['ignore_screens']);

  /// The share of the visits.
  final double sampleRate;

  /// The share of the other ones that goes when there is an error.
  final double onError;
  final List<RegExp> _screens;
  final List<RegExp> _ignored;

  /// `null`: nothing is to be recorded.
  static Wanted? read(Map<Object?, Object?> replay) {
    if (replay['enabled'] != true) return null;
    final wanted = Wanted._(replay);
    return wanted.sampleRate > 0 || wanted.onError > 0 ? wanted : null;
  }

  /// Whether this [screen] is one to record. The ones never to record win.
  bool has(String screen) => !matches(_ignored, screen) && (_screens.isEmpty || matches(_screens, screen));

  static double _rate(Object? value) => value is num && value >= 0 && value <= 1 ? value.toDouble() : 0;
}

/// Whether [screen] is one of these.
bool matches(List<RegExp> patterns, String screen) => patterns.any((p) => p.hasMatch(screen));

/// In each one, `*` is any stretch, slashes too.
List<RegExp> patternsOf(Object? names) => [
  if (names is Iterable)
    for (final name in names)
      if (name is String && name.trim().isNotEmpty)
        RegExp('^${name.trim().split('*').map(RegExp.escape).join('.*')}\$', dotAll: true),
];
