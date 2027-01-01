import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'android_bridge.dart';
import 'log.dart';
import 'tools.dart';

bool get runningOnHeadset => AndroidBridge.instance.active;

ProcessResult _processOk([Object stdout = '']) =>
    ProcessResult(0, 0, stdout, '');

Future<void> _copyLocalPath(String source, String destination) async {
  final srcType = await FileSystemEntity.type(source);
  if (srcType == FileSystemEntityType.notFound) {
    throw StateError('File not found: $source');
  }
  if (source == destination) return;
  if (srcType == FileSystemEntityType.directory) {
    final dest = Directory(destination);
    await dest.create(recursive: true);
    await for (final entry in Directory(source).list()) {
      await _copyLocalPath(
        entry.path,
        '${destination.replaceAll(RegExp(r'/+$'), '')}/${entry.path.split(Platform.pathSeparator).last}',
      );
    }
    return;
  }
  var target = destination;
  if (await FileSystemEntity.isDirectory(destination)) {
    final name = source.split(Platform.pathSeparator).last;
    target = '$destination${Platform.pathSeparator}$name';
    if (source == target) return;
  }
  await File(target).parent.create(recursive: true);
  await File(source).copy(target);
}

String? _firstQuoted(String cmd) {
  final args = _quotedArgs(cmd);
  return args.isEmpty ? null : args.first;
}

List<String> _quotedArgs(String cmd) {
  final args = <String>[];
  var i = 0;
  while (i < cmd.length) {
    final start = cmd.indexOf("'", i);
    if (start < 0) break;
    final value = StringBuffer();
    i = start + 1;
    while (i < cmd.length) {
      if (cmd[i] != "'") {
        value.write(cmd[i]);
        i++;
        continue;
      }
      if (i + 3 < cmd.length &&
          cmd[i + 1] == r'\' &&
          cmd[i + 2] == "'" &&
          cmd[i + 3] == "'") {
        value.write("'");
        i += 4;
        continue;
      }
      i++;
      break;
    }
    args.add(value.toString());
  }
  return args;
}

String _lsMode(FileSystemEntityType type) =>
    type == FileSystemEntityType.directory ? 'drwxrwxr-x' : '-rw-rw----';

String _lsDate(DateTime value) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${value.year}-${two(value.month)}-${two(value.day)} '
      '${two(value.hour)}:${two(value.minute)}';
}

Future<(int, List<(int, String)>)> _localDiskUsage(
  FileSystemEntity entity,
) async {
  if (entity is File) {
    final size = await entity.length();
    return (size, [(size, entity.path)]);
  }
  var total = 0;
  final rows = <(int, String)>[];
  if (entity is Directory) {
    await for (final child in entity.list()) {
      final childUsage = await _localDiskUsage(child);
      total += childUsage.$1;
      rows.addAll(childUsage.$2);
    }
  }
  rows.add((total, entity.path));
  return (total, rows);
}

String shellQuote(String value) => "'${value.replaceAll("'", "'\\''")}'";

class DeviceInfo {
  String addr;
  String serial;
  String model;
  String product;
  String firmware;
  String displayId;
  String oemState;
  String matrixVersion;
  String androidRelease;
  int batteryPct;
  bool charging;
  int freeBytes;
  int totalBytes;
  bool wifi;
  int uptimeSec;
  String signalDbm;

  DeviceInfo({
    this.addr = '',
    this.serial = '',
    this.model = '',
    this.product = '',
    this.firmware = '',
    this.displayId = '',
    this.oemState = '',
    this.matrixVersion = '',
    this.androidRelease = '',
    this.batteryPct = -1,
    this.charging = false,
    this.freeBytes = 0,
    this.totalBytes = 0,
    this.wifi = false,
    this.uptimeSec = 0,
    this.signalDbm = '',
  });

  static const matrixPackage = 'com.bytedance.pico.matrix';

  bool get matrixCracked => matrixVersion.startsWith('9.9.9');
  bool get matrixAndroid10InstallBug =>
      matrixCracked && androidRelease.startsWith('10');
  bool get isPhoenixOvs =>
      model.toLowerCase().contains('phoenix') ||
      product.toLowerCase().contains('phoenix');
  String get matrixText => matrixCracked ? '$matrixVersion ✓' : matrixVersion;
}

/// Thin wrapper over the adb binary, mirroring ADBController.
class Adb {
  Adb._();
  static final Adb instance = Adb._();

  String? _adbPath;
  String? device; // selected serial / host:port

  Future<String?> _adb() async {
    _adbPath ??= await Tools.instance.adb();
    return _adbPath;
  }

  Future<bool> get available async => runningOnHeadset || await _adb() != null;

  List<String> _base() {
    final a = <String>[];
    if (device != null && device!.isNotEmpty) a.addAll(['-s', device!]);
    return a;
  }

  Future<ProcessResult> run(
    List<String> args, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final adb = await _adb();
    if (adb == null) {
      dlog('adb binary not found');
      throw StateError('adb not found');
    }
    final r = await Process.run(adb, args).timeout(timeout);
    if (r.exitCode != 0) {
      final err = '${r.stderr}'.trim();
      dlog('adb ${args.join(' ')} -> exit ${r.exitCode}: $err');
    }
    return r;
  }

  Future<String> out(
    List<String> args, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final r = await run(args, timeout: timeout);
    return '${r.stdout}'.trim();
  }

  Future<String> shell(
    String cmd, {
    Duration timeout = const Duration(seconds: 30),
  }) {
    if (runningOnHeadset) return _localShell(cmd);
    return out(_base() + ['shell', cmd], timeout: timeout);
  }

  Future<String> _localShell(String cmd) async {
    if (cmd.startsWith('ls -la ')) {
      final path = _firstQuoted(cmd);
      if (path == null) return '__NOENT__';
      final dir = Directory(path);
      if (!await dir.exists()) return '__NOENT__';
      final rows = <String>[];
      await for (final entry in dir.list()) {
        final stat = await entry.stat();
        final name = entry.path.split('/').last;
        rows.add(
          '${_lsMode(stat.type)} 1 root root ${stat.size} '
          '${_lsDate(stat.modified)} $name',
        );
      }
      return rows.join('\n');
    }
    if (cmd.startsWith('mkdir -p ')) {
      final path = _firstQuoted(cmd);
      if (path != null) await Directory(path).create(recursive: true);
      return '';
    }
    if (cmd.startsWith('mv ')) {
      final args = _quotedArgs(cmd);
      if (args.length >= 2) {
        await FileSystemEntity.type(args[0]).then((type) async {
          if (type == FileSystemEntityType.directory) {
            await Directory(args[0]).rename(args[1]);
          } else {
            await File(args[0]).rename(args[1]);
          }
        });
      }
      return '';
    }
    if (cmd.startsWith('rm -rf ')) {
      final path = _firstQuoted(cmd);
      if (path != null) {
        final type = await FileSystemEntity.type(path);
        if (type == FileSystemEntityType.directory) {
          await Directory(path).delete(recursive: true);
        } else if (type != FileSystemEntityType.notFound) {
          await File(path).delete();
        }
      }
      return '';
    }
    if (cmd.startsWith('[ -d ')) {
      final path = _firstQuoted(cmd);
      return path != null && await Directory(path).exists() ? 'yes' : 'no';
    }
    if (cmd.startsWith('du -ak ')) {
      final path = _firstQuoted(cmd);
      if (path == null) return '';
      final type = await FileSystemEntity.type(path);
      if (type == FileSystemEntityType.notFound) return '';
      final entity = type == FileSystemEntityType.directory
          ? Directory(path)
          : File(path);
      final sizes = (await _localDiskUsage(entity)).$2;
      sizes.sort((a, b) => b.$1.compareTo(a.$1));
      final limitMatch = RegExp(r'head -(\d+)').firstMatch(cmd);
      final limit = int.tryParse(limitMatch?.group(1) ?? '') ?? sizes.length;
      return sizes
          .take(limit)
          .map((e) => '${(e.$1 / 1024).ceil()}\t${e.$2}')
          .join('\n');
    }
    throw StateError('adb shell is not available on the headset');
  }

  /// Returns (serial, status) pairs from `adb devices`.
  Future<List<(String, String)>> devices() async {
    if (runningOnHeadset) return [('on-device', 'device')];
    final s = await out(['devices']);
    final out2 = <(String, String)>[];
    for (final line in const LineSplitter().convert(s)) {
      final l = line.trim();
      if (l.isEmpty || l.startsWith('List of devices')) continue;
      final parts = l.split(RegExp(r'\s+'));
      if (parts.length >= 2) out2.add((parts[0], parts[1]));
    }
    return out2;
  }

  Future<String> getProp(String prop) => shell('getprop ${shellQuote(prop)}');

  Future<Map<String, String>> getProps(List<String> props) async {
    final res = <String, String>{};
    for (final pr in props) {
      res[pr] = await getProp(pr);
    }
    return res;
  }

  Future<int> batteryPct() async {
    final s = await shell('dumpsys battery | grep level');
    final m = RegExp(r'level:\s*(\d+)').firstMatch(s);
    return m == null ? -1 : int.parse(m.group(1)!);
  }

  Future<bool> charging() async {
    final s = await shell('dumpsys battery | grep -E "status|powered"');
    return RegExp(
      r'status:\s*[235]|powered:\s*1|AC powered:\s*true',
      caseSensitive: false,
    ).hasMatch(s);
  }

  /// (free, total) bytes of /sdcard via `df`.
  Future<(int, int)> freeMem() async {
    final s = await shell('df /sdcard | tail -1');
    final parts = s.split(RegExp(r'\s+'));
    if (parts.length >= 4) {
      final total = (int.tryParse(parts[1]) ?? 0) * 1024;
      final avail = (int.tryParse(parts[3]) ?? 0) * 1024;
      return (avail, total);
    }
    return (0, 0);
  }

  Future<String> packageVersion(String pkg) async {
    if (runningOnHeadset) {
      try {
        final info = await AndroidBridge.instance.packageInfo(pkg);
        return '${info['versionName'] ?? ''}';
      } catch (_) {
        return '';
      }
    }
    final s = await shell(
      'dumpsys package ${shellQuote(pkg)} | grep -m1 versionName',
    );
    final m = RegExp(r'versionName=([^\s]+)').firstMatch(s);
    return m?.group(1) ?? '';
  }

  Future<String> uptime() => shell('cat /proc/uptime');

  Future<List<String>> ls(String path) async {
    final s = await shell('ls -la ${shellQuote(path)}');
    return const LineSplitter().convert(s);
  }

  Future<void> rm(String path) => shell('rm -rf ${shellQuote(path)}');

  Future<void> mkdir(String path) => shell('mkdir -p ${shellQuote(path)}');

  Future<void> move(String from, String to) =>
      shell('mv ${shellQuote(from)} ${shellQuote(to)}');

  Future<ProcessResult> push(
    String local,
    String remote, {
    Duration timeout = const Duration(minutes: 30),
  }) async {
    if (runningOnHeadset) {
      await _copyLocalPath(local, remote);
      return _processOk();
    }
    return run(_base() + ['push', local, remote], timeout: timeout);
  }

  Future<ProcessResult> pull(
    String remote,
    String local, {
    Duration timeout = const Duration(minutes: 30),
  }) async {
    if (runningOnHeadset) {
      await _copyLocalPath(remote, local);
      return _processOk();
    }
    return run(_base() + ['pull', remote, local], timeout: timeout);
  }

  /// pm install with optional extra flags (e.g. -i com.picovr.store).
  /// Push an APK then `pm install` it on the device — used for paths
  /// with characters adb can't handle directly.
  Future<String> installOnDevice(
    String localApk, {
    String? installer,
    bool grantAll = true,
  }) async {
    if (runningOnHeadset) {
      final res = await AndroidBridge.instance.installApk(localApk);
      if (res['success'] == true) return 'Success';
      return '${res['message'] ?? 'Install failed'}';
    }
    const tmp = '/data/local/tmp/_smpico_install.apk';
    final pushed = await push(
      localApk,
      tmp,
      timeout: const Duration(minutes: 10),
    );
    if (pushed.exitCode != 0) {
      final error = '${pushed.stderr}'.trim();
      return 'adb push failed: $error';
    }
    final localSize = await File(localApk).length();
    final remoteSize = int.tryParse(
      (await shell('stat -c %s ${shellQuote(tmp)}')).trim(),
    );
    if (remoteSize != localSize) {
      await shell('rm -f ${shellQuote(tmp)}');
      return 'adb push incomplete: $remoteSize of $localSize bytes';
    }
    var cmd = 'pm install -r';
    if (grantAll) cmd += ' -g';
    if (installer != null) cmd += ' -i ${shellQuote(installer)}';
    cmd += ' $tmp; rm -f $tmp';
    return shell(cmd, timeout: const Duration(minutes: 15));
  }

  Future<String> uninstall(String pkg, {bool forUser = false}) async {
    if (runningOnHeadset) {
      final res = await AndroidBridge.instance.uninstallPackage(pkg);
      if (res['success'] == true) return 'Success';
      return '${res['message'] ?? 'Uninstall failed'}';
    }
    final q = shellQuote(pkg);
    return shell(
      forUser ? 'pm uninstall -k --user 0 $q' : 'pm uninstall $q',
      timeout: const Duration(minutes: 5),
    );
  }

  Future<List<String>> listPackages({bool thirdPartyOnly = true}) async {
    if (runningOnHeadset) {
      final packages = await AndroidBridge.instance.listPackages();
      return [for (final package in packages) '${package['packageName'] ?? ''}']
          .where((e) => e.isNotEmpty)
          .toList()
        ..sort();
    }
    final s = await shell(
      thirdPartyOnly ? 'pm list packages -3' : 'pm list packages',
    );
    return const LineSplitter()
        .convert(s)
        .map((l) => l.replaceFirst('package:', '').trim())
        .where((l) => l.isNotEmpty)
        .toList()
      ..sort();
  }

  Future<void> tcpip() => run(_base() + ['tcpip', '5555']);

  Future<String> connect(String addr) =>
      out(['connect', '$addr:5555'], timeout: const Duration(seconds: 15));

  Future<void> reboot() {
    if (runningOnHeadset) {
      throw StateError('Reboot is not available on the headset');
    }
    return shell('reboot');
  }

  Future<void> shutdown() {
    if (runningOnHeadset) {
      throw StateError('Shutdown is not available on the headset');
    }
    return shell('reboot -p');
  }

  Future<DeviceInfo> details() async {
    final d = DeviceInfo();
    if (runningOnHeadset) {
      final native = await AndroidBridge.instance.deviceInfo();
      d.serial = '${native['serial'] ?? 'on-device'}';
      d.wifi = false;
      d.product = '${native['product'] ?? ''}';
      d.model = '${native['model'] ?? d.product}';
      d.firmware = '${native['firmware'] ?? ''}';
      d.displayId = '${native['displayId'] ?? ''}';
      d.oemState = '';
      d.matrixVersion = '${native['matrixVersion'] ?? ''}';
      d.androidRelease = '${native['androidRelease'] ?? ''}';
      d.batteryPct = (native['batteryPct'] as num?)?.round() ?? -1;
      d.charging = native['charging'] == true;
      d.freeBytes = (native['freeBytes'] as num?)?.round() ?? 0;
      d.totalBytes = (native['totalBytes'] as num?)?.round() ?? 0;
      d.uptimeSec = (native['uptimeSec'] as num?)?.round() ?? 0;
      return d;
    }
    d.serial = device ?? '';
    d.wifi = d.serial.contains(':');
    d.product = await getProp('ro.product.name');
    final model = await getProp('pxr.vendorhw.product.model');
    d.model = model.isNotEmpty ? model : d.product;
    d.firmware = await getProp('ro.pui.build.version');
    d.displayId = await getProp('ro.build.display.id');
    d.oemState = await getProp('ro.oem.state');
    d.matrixVersion = await packageVersion(DeviceInfo.matrixPackage);
    d.androidRelease = await getProp('ro.build.version.release');
    d.batteryPct = await batteryPct();
    d.charging = await charging();
    final mem = await freeMem();
    d.freeBytes = mem.$1;
    d.totalBytes = mem.$2;
    try {
      final up = await uptime();
      d.uptimeSec = (double.tryParse(up.split(' ').first) ?? 0).round();
    } catch (_) {}
    if (d.wifi) {
      final s = await shell('cat /proc/net/wireless 2>/dev/null | tail -1');
      final m = RegExp(r'(-\d+)\.').firstMatch(s);
      if (m != null) d.signalDbm = m.group(1)!;
    }
    return d;
  }

  Future<bool> isAsleep() async {
    final s = await shell('dumpsys power | grep mWakefulness=');
    return s.contains('Asleep') || s.contains('Dozing');
  }

  Future<void> wake() => shell('input keyevent KEYCODE_WAKEUP');

  Future<void> grantAllPermissions(String pkg) async {
    final perms = await shell(
      'dumpsys package ${shellQuote(pkg)} | grep -E "requested permissions|android.permission"',
    );
    final names = <String>{};
    for (final line in const LineSplitter().convert(perms)) {
      final m = RegExp(r'(android\.permission\.[A-Z_0-9]+)').firstMatch(line);
      if (m != null) names.add(m.group(1)!);
    }
    for (final name in names) {
      await shell('pm grant ${shellQuote(pkg)} ${shellQuote(name)}')
          .catchError((_) => '');
    }
  }

  /// Pull the launcher icon for a package as PNG bytes (best effort):
  /// finds the APK path, extracts the icon resource.
  Future<List<String>> packageApkPaths(String pkg) async {
    if (runningOnHeadset) {
      final info = await AndroidBridge.instance.packageInfo(pkg);
      final paths = [
        for (final path in (info['apkPaths'] as List?) ?? const []) '$path',
      ];
      if (paths.isNotEmpty) return paths;
      final path = '${info['apkPath'] ?? ''}';
      return path.isEmpty ? [] : [path];
    }
    final s = await shell('pm path ${shellQuote(pkg)}');
    return RegExp(r'package:(/[^\s]+\.apk)')
        .allMatches(s)
        .map((m) => m.group(1)!)
        .toList();
  }

  Future<String?> packageApkPath(String pkg) async {
    final paths = await packageApkPaths(pkg);
    return paths.isEmpty ? null : paths.first;
  }

  Future<String> launchApp(String pkg) async {
    if (runningOnHeadset) {
      await AndroidBridge.instance.launchPackage(pkg);
      return 'Success';
    }
    final act = await shell(
      "cmd package resolve-activity --brief ${shellQuote(pkg)} 2>/dev/null | tail -1",
    );
    if (act.contains('/')) {
      return shell('am start -n ${shellQuote(act)}');
    }
    return shell(
      'monkey -p ${shellQuote(pkg)} -c android.intent.category.LAUNCHER 1',
    );
  }
}
