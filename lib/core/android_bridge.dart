import 'dart:io';

import 'package:flutter/services.dart';

class AndroidBridge {
  AndroidBridge._();
  static final AndroidBridge instance = AndroidBridge._();

  static const _channel = MethodChannel('smpico/device');

  bool get active => Platform.isAndroid;

  Future<Map<String, Object?>> _map(
    String method, [
    Map<String, Object?>? args,
  ]) async {
    final value = await _channel.invokeMapMethod<String, Object?>(method, args);
    return value ?? <String, Object?>{};
  }

  Future<Map<String, Object?>> deviceInfo() => _map('deviceInfo');

  Future<List<Map<String, Object?>>> listPackages() async {
    final value = await _channel.invokeListMethod<Map<Object?, Object?>>(
      'listPackages',
    );
    return [
      for (final item in value ?? const <Map<Object?, Object?>>[])
        item.map((key, value) => MapEntry('$key', value)),
    ];
  }

  Future<Map<String, Object?>> packageInfo(String packageName) =>
      _map('packageInfo', {'packageName': packageName});

  Future<Uint8List?> packageIcon(String packageName) => _channel
      .invokeMethod<Uint8List>('packageIcon', {'packageName': packageName});

  Future<Map<String, Object?>> installApk(String path) =>
      _map('installApk', {'path': path});

  Future<Map<String, Object?>> uninstallPackage(String packageName) =>
      _map('uninstallPackage', {'packageName': packageName});

  Future<void> launchPackage(String packageName) => _channel.invokeMethod<void>(
    'launchPackage',
    {'packageName': packageName},
  );

  Future<({bool install, bool storage})> permissionsStatus() async {
    final value = await _map('permissionsStatus');
    return (
      install: value['install'] == true,
      storage: value['storage'] == true,
    );
  }

  Future<bool> canWritePath(String path) async {
    final value = await _map('canWritePath', {'path': path});
    return value['writable'] == true;
  }

  Future<void> openInstallSettings() =>
      _channel.invokeMethod<void>('openInstallSettings');

  Future<void> openStorageSettings() =>
      _channel.invokeMethod<void>('openStorageSettings');
}
