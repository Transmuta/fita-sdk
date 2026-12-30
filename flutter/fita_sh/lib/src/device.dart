// The device: what the core asks of the platform (the folder, the app's version, the system). Without Flutter,
// so that the core runs in a plain Dart program (the proof of the symbols, in a compiled executable). The real
// one is in `channel_device.dart`; in the tests, a fake one.

/// What the device says about itself, once, in `init`.
class DeviceInfo {
  /// What the device says.
  const DeviceInfo({
    this.dir,
    this.appId,
    this.appVersion,
    this.appBuild,
    this.processStart,
    this.os,
    this.contexts = const {},
  });

  /// The SDK's folder on the device, outside the backup, or `null` (the queue stays in memory).
  final String? dir;

  /// The app's id (`com.shop.app`), the default `service`.
  final String? appId;

  /// The app's version (`2.14.1`).
  final String? appVersion;

  /// The build number (`42`).
  final String? appBuild;

  /// When the app's process started, in ms since 1970, for the startup time.
  final int? processStart;

  /// The system's name on the device's traces: `Android`, `iOS` or `iPadOS`. Elsewhere, `null`.
  final String? os;

  /// The system, the device and the app, for the error's `contexts`.
  final Map<String, Object?> contexts;
}

/// A start of the app, measured by the native part: when it began, in ms since 1970, and how long it took.
typedef AppStart = ({bool cold, int at, Duration took});

/// What the core asks of the platform.
abstract class Device {
  /// What the device says about itself.
  Future<DeviceInfo> info();

  /// Turns on the native SDK only for crashes and the watchdog.
  Future<void> startNative(Map<String, Object?> config);

  /// The user, the variants they saw and the screen, for a native crash to carry.
  void scope(String? userId, Map<String, String> flags, String? screen);

  /// Turns off the native SDK, sending what it has.
  Future<bool> closeNative(Duration timeout);

  /// The next start of the app that ends, or `null` when the native part does not measure them. Never throws.
  Future<AppStart?> nextStart();

  /// The app's first frame is on the screen, since [ago]; `null` when it was before the SDK was on.
  void drawn(Duration? ago);

  /// Whether the device has a way out to the internet, or `null` when it cannot tell. Never throws.
  Future<bool?> isOnline();

  /// Writes an SDK warning to the device's console (Logcat, Xcode's console).
  void print(String line);
}
