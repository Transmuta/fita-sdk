// The real device: the bridge to the native part of this package (each platform's FitaShPlugin). It tells what
// only the platform knows, and turns on the Android and iOS SDKs that come inside, only for native crashes and
// the main thread watchdog. Without it (a test, the desktop), Dart carries on alone, with the queue in memory.

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';

import 'device.dart';

/// The real device, through the plugin's channel.
class ChannelDevice implements Device {
  static const _channel = MethodChannel('sh.fita/flutter');

  @override
  Future<DeviceInfo> info() async {
    Map<Object?, Object?>? raw;
    try {
      raw = await _channel.invokeMapMethod<Object?, Object?>('info');
    } catch (_) {
      // without the plugin (a test, a platform without the native part): the queue stays in memory
    }
    final m = raw ?? const {};
    String? text(String name) => switch (m[name]) {
      final String value when value.isNotEmpty => value,
      _ => null,
    };
    int? number(String name) => switch (m[name]) {
      final int value => value,
      _ => null,
    };
    final appId = text('appId');
    final appVersion = text('appVersion');
    final appBuild = text('appBuild');
    return DeviceInfo(
      dir: text('dir'),
      appId: appId,
      appVersion: appVersion,
      appBuild: appBuild,
      processStart: number('processStart'),
      os: text('systemName') ?? text('os'),
      contexts: {
        'os': {'name': text('os') ?? _osName, 'version': ?text('osVersion'), 'api_level': ?number('apiLevel')},
        'device': {
          'family': text('family') ?? _osName,
          for (final name in const ['manufacturer', 'brand', 'model', 'arch']) name: ?text(name),
        },
        'app': {'app_identifier': ?appId, 'app_version': ?appVersion, 'app_build': ?appBuild},
        'runtime': {'name': 'dart', 'version': Platform.version.split(' ').first},
      },
    );
  }

  static String get _osName => Platform.isAndroid
      ? 'Android'
      : Platform.isIOS
      ? 'iOS'
      : Platform.operatingSystem;

  @override
  Future<void> startNative(Map<String, Object?> config) async {
    try {
      await _channel.invokeMethod<void>('start', config);
    } catch (_) {
      // without the native part, Dart carries on alone
    }
  }

  @override
  void scope(String? userId, Map<String, String> flags, String? screen) {
    unawaited(
      _channel
          .invokeMethod<void>('scope', {'userId': userId, 'flags': flags, 'screen': screen})
          .then((_) {}, onError: (Object _) {}),
    );
  }

  @override
  Future<bool> closeNative(Duration timeout) async {
    try {
      return await _channel.invokeMethod<bool>('close', {'timeoutMs': timeout.inMilliseconds}) ?? true;
    } catch (_) {
      return true;
    }
  }

  @override
  Future<AppStart?> nextStart() async {
    try {
      final start = await _channel.invokeMapMethod<Object?, Object?>('nextStart');
      return switch (start) {
        {'cold': final bool cold, 'at': final int at, 'ms': final int ms} when ms >= 0 => (
          cold: cold,
          at: at,
          took: Duration(milliseconds: ms),
        ),
        _ => null,
      };
    } catch (_) {
      return null;
    }
  }

  @override
  void drawn(Duration? ago) => unawaited(
    _channel.invokeMethod<void>('drawn', {'agoMs': ago?.inMilliseconds}).then((_) {}, onError: (Object _) {}),
  );

  @override
  Future<bool?> isOnline() async {
    try {
      return await _channel.invokeMethod<bool>('online');
    } catch (_) {
      return null;
    }
  }

  // outside the SDK's zone: the warning does not come back as a log
  @override
  void print(String line) => Zone.root.print(line);
}
