// The configuration after being read and checked: the `--dart-define` constants win over the code, and what is
// missing comes from the device (the app's id and version). Without a key, with the secret key or with an
// unencrypted address, there is no configuration, and the SDK does not turn on.

import 'client.dart' show userAgent;
import 'device.dart';
import 'guard.dart';
import 'keys.dart';
import 'limits.dart';
import 'options.dart';
import 'redact.dart';
import 'text.dart';

/// The log levels, with the priority of each one in the queue.
const levels = {'debug': 0, 'info': 1, 'warn': 2, 'error': 3};

// the systems whose traces Fita takes (`os_names`, in contract/device_spans.json)
const _phones = {'Android', 'iOS', 'iPadOS'};

/// What the SDK needs to know to work. It does not change after `init`.
class Config {
  Config._({
    required this.key,
    required this.host,
    required this.service,
    required this.env,
    required this.release,
    required this.minLevel,
    required this.policy,
    required this.batch,
    required this.burst,
    required this.bufferBytes,
    required this.keepProperties,
    required this.options,
    required this.device,
  });

  /// The project's public key.
  final String key;

  /// The ingest host, without a trailing slash.
  final String host;

  /// The app's name in the logs and in the errors.
  final String service;

  /// The environment.
  final String env;

  /// The app's version, or `null`.
  final String? release;

  /// The minimum log level, as in [levels].
  final int minLevel;

  /// What does not leave the app.
  final Policy policy;

  /// How logs and events are gathered.
  final FitaBatch batch;

  /// The burst cap on logs.
  final FitaBurst burst;

  /// The cap on what waits on the device.
  final int bufferBytes;

  /// The user's properties that Fita keeps.
  final List<String> keepProperties;

  /// The options as the app passed them, for what needs no checking.
  final FitaOptions options;

  /// What the device said about itself.
  final DeviceInfo device;

  /// In `development`, what would be sent goes to the console, and nothing is sent.
  bool get dryRun => env == 'development';

  /// Whether the device's traces can go: on a phone, not off in the code, and not in `development`. Fita says how many.
  bool get traces => options.traces && !dryRun && _phones.contains(device.os);

  /// The headers of the JSON requests.
  Map<String, String> get headers => {
    'authorization': 'Bearer $key',
    'content-type': 'application/json',
    'user-agent': userAgent,
  };

  /// The ones for the error's envelope, which carries the key in Sentry's format.
  Map<String, String> get envelopeHeaders => {
    'content-type': 'application/x-sentry-envelope',
    'x-sentry-auth': 'Sentry sentry_version=7, sentry_key=$key, sentry_client=$userAgent',
    'user-agent': userAgent,
  };

  /// Whether the app left the SDK on.
  static bool isEnabled(FitaOptions options, Map<String, String> environment) {
    final enabled = firstText([environment['FITA_ENABLED']])?.toLowerCase();
    return enabled == null ? options.enabled : !const ['0', 'false', 'no', 'off'].contains(enabled);
  }

  /// Reads the key, the options and the [environment] (`--dart-define`), and asks the device for what is missing.
  /// `null` if the SDK must not turn on; when that is because of a mistake, the warning says which one.
  static Future<Config?> read(
    String? rawKey,
    FitaOptions options,
    Map<String, String> environment,
    Device device,
    Guard guard,
  ) async {
    String? define(String name) => firstText([environment[name]]);

    if (!isEnabled(options, environment)) return null;
    final key = _publicKey(define('FITA_KEY') ?? rawKey, guard);
    if (key == null) return null;
    final custom = define('FITA_HOST') ?? options.host;
    final host = custom != null ? safeHost(custom) : regionHost(key.region!);
    if (host == null) {
      guard.warn(
        'init:host',
        'the host must use HTTPS (HTTP only for the machine itself): the key cannot cross the network '
            'unencrypted. The SDK stays off.',
      );
      return null;
    }
    final env = define('FITA_ENV') ?? firstText([options.env]) ?? 'production';
    final asked = firstText([define('FITA_LOG_LEVEL'), options.logLevel]);
    final level = readLevel(asked, env, levels.keys, guard.warn);
    final policy = _policy(options.redact, guard);
    final batch = readBatch(options.batch, guard.warn);
    final burst = readBurst(options.burst, guard.warn);
    final buffer = readBuffer(options.bufferBytes, guard.warn);
    final info = await device.info();
    final release = firstText([define('FITA_RELEASE'), options.release, _appRelease(info)]);
    if (release == null && env != 'development') {
      guard.warn(
        'init:release',
        'no release: without the app\'s version, Fita cannot tell which one an error started in. Pass it in '
            'FitaOptions(release: …).',
      );
    }
    return Config._(
      key: key.value!,
      host: host,
      service: firstText([define('FITA_SERVICE'), options.service, info.appId]) ?? 'flutter',
      env: env,
      release: release,
      minLevel: levels[level]!,
      policy: policy,
      batch: batch,
      burst: burst,
      bufferBytes: buffer,
      keepProperties: [
        for (final name in options.keepProperties)
          if (name.trim().isNotEmpty) name.trim(),
      ],
      options: options,
      device: info,
    );
  }

  static Key? _publicKey(String? raw, Guard guard) {
    final key = parseKey(raw);
    if (!key.ok) {
      guard.warn('init:key', '${key.error}: the SDK stays off. Use the project\'s public key (fita_br_pub_…).');
      return null;
    }
    if (key.kind == 'secret') {
      guard.print(
        'the SECRET key is in the app\'s code, in plain sight of anyone who opens the app: the SDK stays off. Replace '
        'it with the public key (fita_br_pub_…) and rotate the secret one in the project settings.',
      );
      return null;
    }
    return key;
  }

  static Policy _policy(FitaRedact o, Guard guard) {
    final policy = Policy(fields: o.fields, expressions: o.expressions, allow: o.allow, patterns: o.patterns);
    if (policy.released.isNotEmpty) {
      guard.warn(
        'init:allow',
        'redact.allow lets ${policy.released.join(', ')} through: the value goes to Fita in the clear.',
      );
    }
    return policy;
  }

  // the version and the build number (`2.14.1+42`), or only the version when both are the same
  static String? _appRelease(DeviceInfo info) {
    final DeviceInfo(appVersion: version, appBuild: build) = info;
    return version == null || build == null || build == version ? version : '$version+$build';
  }
}
