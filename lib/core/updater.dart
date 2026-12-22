import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;

import 'android_bridge.dart';
import 'archive_extract.dart';
import 'log.dart';
import 'paths.dart';

class UpdateInfo {
  final String version;
  final int size;
  final String sha256;
  final String url;
  final String notes;
  final String assetName;
  final String releaseUrl;

  UpdateInfo(
    this.version,
    this.size,
    this.sha256,
    this.url,
    this.notes,
    this.assetName,
    this.releaseUrl,
  );

  bool get canDownload => url.isNotEmpty && assetName.isNotEmpty;
}

enum UpdateStage {
  idle,
  checking,
  available,
  downloading,
  ready,
  installing,
  error,
}

bool isNewerVersion(String remote, String local) {
  List<int> parts(String v) => v
      .split('.')
      .map((e) => int.tryParse(e.replaceAll(RegExp(r'[^0-9].*'), '')) ?? 0)
      .toList();
  final a = parts(remote), b = parts(local);
  for (var i = 0; i < a.length || i < b.length; i++) {
    final x = i < a.length ? a[i] : 0;
    final y = i < b.length ? b[i] : 0;
    if (x != y) return x > y;
  }
  return false;
}

String? updateAssetName(String operatingSystem, String abi) {
  final arm64 = abi.contains('arm64');
  switch (operatingSystem) {
    case 'android':
      return 'smpico-android.apk';
    case 'windows':
      return arm64 ? 'smpico-windows-arm64.zip' : 'smpico-windows-x86_64.zip';
    case 'linux':
      return arm64 ? 'smpico-linux-arm64.tar.gz' : 'smpico-linux-x86_64.tar.gz';
    case 'macos':
      return 'smpico-macos-arm64.zip';
  }
  return null;
}

Map<String, String> parseSha256Sums(String body) {
  final out = <String, String>{};
  for (final line in const LineSplitter().convert(body)) {
    final match = RegExp(r'^([0-9a-fA-F]{64})\s+\*?(.+)$')
        .firstMatch(line.trim());
    if (match != null) out[match.group(2)!] = match.group(1)!.toLowerCase();
  }
  return out;
}

String _posixShellQuote(String value) => "'${value.replaceAll("'", "'\\''")}'";

String powerShellQuote(String value) => "'${value.replaceAll("'", "''")}'";

String buildWindowsUpdateScript({
  required int processId,
  required String sourceDir,
  required String targetDir,
  required String executable,
}) {
  return '''
\$processId = $processId
while (Get-Process -Id \$processId -ErrorAction SilentlyContinue) {
  Start-Sleep -Milliseconds 250
}
Copy-Item -Path (Join-Path ${powerShellQuote(sourceDir)} '*') -Destination ${powerShellQuote(targetDir)} -Recurse -Force
Start-Process -FilePath ${powerShellQuote(executable)}
''';
}

String buildLinuxUpdateScript({
  required int processId,
  required String sourceDir,
  required String targetDir,
  required String executable,
}) {
  return '''
#!/bin/sh
while kill -0 $processId 2>/dev/null; do
  sleep 0.2
done
cp -a ${_posixShellQuote(sourceDir)}/. ${_posixShellQuote(targetDir)}/ || exit 1
chmod +x ${_posixShellQuote(executable)} 2>/dev/null || true
nohup ${_posixShellQuote(executable)} >/dev/null 2>&1 &
''';
}

String buildMacUpdateScript({
  required int processId,
  required String sourceApp,
  required String targetApp,
  required String backupApp,
}) {
  return '''
#!/bin/sh
while kill -0 $processId 2>/dev/null; do
  sleep 0.2
done
rm -rf ${_posixShellQuote(backupApp)}
mv ${_posixShellQuote(targetApp)} ${_posixShellQuote(backupApp)} || exit 1
if cp -R ${_posixShellQuote(sourceApp)} ${_posixShellQuote(targetApp)}; then
  chmod +x ${_posixShellQuote(p.join(targetApp, 'Contents', 'MacOS', 'smpico'))} 2>/dev/null || true
  open ${_posixShellQuote(targetApp)}
else
  rm -rf ${_posixShellQuote(targetApp)}
  mv ${_posixShellQuote(backupApp)} ${_posixShellQuote(targetApp)}
  exit 1
fi
''';
}

class Updater extends ChangeNotifier {
  Updater._([Dio? dio])
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 30),
            ),
          );

  factory Updater.forTesting(Dio dio) => Updater._(dio);

  static final Updater instance = Updater._();

  static String appVersion = '1.0.0';
  static const updatesRepo = 'HttpAnimations/smpico';

  final Dio _dio;
  Future<void>? _checkRun;

  bool checking = false;
  UpdateInfo? available;
  String? error;
  UpdateStage stage = UpdateStage.idle;
  double downloadProgress = 0;
  String? errorKey;
  String? preparedPath;
  Directory? _workDir;

  Future<void> init() async {
    try {
      appVersion = (await PackageInfo.fromPlatform()).version;
    } catch (_) {}
  }

  Future<void> check() {
    final active = _checkRun;
    if (active != null) return active;
    final run = _check();
    _checkRun = run;
    return run.whenComplete(() {
      if (identical(_checkRun, run)) _checkRun = null;
    });
  }

  Future<void> _check() async {
    checking = true;
    error = null;
    errorKey = null;
    available = null;
    preparedPath = null;
    downloadProgress = 0;
    stage = UpdateStage.checking;
    notifyListeners();
    try {
      appVersion = (await PackageInfo.fromPlatform()).version;
    } catch (_) {}
    try {
      final r = await _dio.get(
        'https://gitlab.com/api/v4/projects/${Uri.encodeComponent(updatesRepo)}/releases/permalink/latest',
      );
      final d = r.data as Map<String, dynamic>;
      final tag = '${d['tag_name']}'.replaceFirst('v', '');
      if (isNewerVersion(tag, appVersion)) {
        final links = ((d['assets']?['links'] as List?) ?? const [])
            .whereType<Map>()
            .toList();
        String assetName =
            updateAssetName(
              Platform.operatingSystem,
              Abi.current().toString(),
            ) ??
            '';
        String assetUrl = '';
        String sha = '';
        String releaseUrl = '${d['_links']?['self'] ?? ''}';

        Map<String, dynamic>? linkNamed(String name) {
          for (final link in links) {
            if ('${link['name']}' == name) {
              return link.cast<String, dynamic>();
            }
          }
          return null;
        }

        String linkUrl(Map<String, dynamic> link) =>
            '${link['direct_asset_url'] ?? link['url'] ?? ''}';

        final sumsLink = linkNamed('SHA256SUMS.txt');
        var sums = <String, String>{};
        if (sumsLink != null) {
          try {
            final sumsResponse = await _dio.get<String>(linkUrl(sumsLink));
            sums = parseSha256Sums(sumsResponse.data ?? '');
          } catch (e) {
            dlog('update checksums unavailable: $e');
          }
        }

        var asset = assetName.isEmpty ? null : linkNamed(assetName);
        if (asset == null && assetName.endsWith('.tar.gz')) {
          assetName = assetName.replaceFirst('.tar.gz', '.zip');
          asset = linkNamed(assetName);
        }
        if (asset != null) {
          assetUrl = linkUrl(asset);
          sha = sums[assetName] ?? '';
        }
        available = UpdateInfo(
          tag,
          0,
          sha,
          assetUrl,
          '${d['description'] ?? ''}',
          asset == null ? '' : assetName,
          releaseUrl,
        );
        stage = UpdateStage.available;
      } else {
        stage = UpdateStage.idle;
      }
    } catch (e) {
      error = '$e';
      stage = UpdateStage.error;
      dlog('update check failed: $e');
    }
    checking = false;
    notifyListeners();
  }

  Future<Directory> _cleanWorkDir() async {
    final dir = Directory(p.join((await AppPaths.workspace()).path, 'updater'));
    if (await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);
    _workDir = dir;
    return dir;
  }

  Future<void> downloadUpdate() async {
    final info = available;
    if (info == null || !info.canDownload) {
      errorKey = 'packageUnavailable';
      error = 'update package unavailable';
      stage = UpdateStage.error;
      notifyListeners();
      return;
    }
    if (stage == UpdateStage.downloading || stage == UpdateStage.installing) {
      return;
    }
    stage = UpdateStage.downloading;
    downloadProgress = 0;
    error = null;
    errorKey = null;
    notifyListeners();
    try {
      if (!Platform.isAndroid && !await desktopUpdateCanWrite()) {
        errorKey = 'installFolderNotWritable';
        error = 'installation folder is not writable';
        stage = UpdateStage.error;
        notifyListeners();
        return;
      }
      final work = await _cleanWorkDir();
      final out = File(p.join(work.path, info.assetName));
      final dio = Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 20),
          receiveTimeout: const Duration(minutes: 10),
        ),
      );
      await dio.download(
        info.url,
        out.path,
        onReceiveProgress: (received, total) {
          if (total > 0) {
            downloadProgress = received / total;
            notifyListeners();
          }
        },
      );
      if (info.sha256.isNotEmpty) {
        final got = sha256.convert(await out.readAsBytes()).toString();
        if (got != info.sha256.toLowerCase()) {
          errorKey = 'checksumMismatch';
          throw StateError('update checksum mismatch');
        }
      }

      if (Platform.isAndroid) {
        preparedPath = out.path;
      } else {
        final extracted = Directory(p.join(work.path, 'files'));
        await extracted.create();
        if (Platform.isMacOS) {
          final result = await Process.run('/usr/bin/unzip', [
            '-q',
            out.path,
            '-d',
            extracted.path,
          ]);
          if (result.exitCode != 0) {
            throw StateError('update extraction failed: ${result.stderr}');
          }
        } else if (out.path.endsWith('.tar.gz')) {
          final result = await Process.run('tar', [
            '-xzf',
            out.path,
            '-C',
            extracted.path,
          ]);
          if (result.exitCode != 0) {
            throw StateError('update extraction failed: ${result.stderr}');
          }
        } else {
          await extractArchiveWithDart(out.path, extracted.path);
        }
        await _validateExtractedUpdate(extracted);
        preparedPath = extracted.path;
      }
      stage = UpdateStage.ready;
    } catch (e) {
      error = '$e';
      stage = UpdateStage.error;
      dlog('update download failed: $e');
    }
    notifyListeners();
  }

  Future<void> _validateExtractedUpdate(Directory extracted) async {
    if (Platform.isMacOS) {
      if (!await Directory(p.join(extracted.path, 'smpico.app')).exists()) {
        throw StateError('smpico.app missing from update package');
      }
      return;
    }
    final exe = File(
      p.join(extracted.path, p.basename(Platform.resolvedExecutable)),
    );
    if (!await exe.exists()) {
      throw StateError(
        '${p.basename(Platform.resolvedExecutable)} missing from update package',
      );
    }
  }

  Future<bool> _canWrite(String path) async {
    try {
      final probe = File(p.join(path, '.smpico-update-probe'));
      await probe.writeAsBytes(const [0]);
      await probe.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<File> _writeUpdateScript() async {
    final work = _workDir;
    final prepared = preparedPath;
    if (work == null || prepared == null) {
      throw StateError('update is not ready');
    }
    final executable = Platform.resolvedExecutable;
    final processId = pid;
    if (Platform.isWindows) {
      final target = File(executable).parent.path;
      final script = File(p.join(work.path, 'update.ps1'));
      final body = buildWindowsUpdateScript(
        processId: processId,
        sourceDir: prepared,
        targetDir: target,
        executable: executable,
      );
      await script.writeAsBytes([0xEF, 0xBB, 0xBF, ...utf8.encode(body)]);
      return script;
    }
    if (Platform.isMacOS) {
      final targetApp = File(executable).parent.parent.parent.path;
      final script = File(p.join(work.path, 'update.sh'));
      await script.writeAsString(
        buildMacUpdateScript(
          processId: processId,
          sourceApp: p.join(prepared, 'smpico.app'),
          targetApp: targetApp,
          backupApp: p.join(work.path, 'smpico-old.app'),
        ),
      );
      return script;
    }
    final target = File(executable).parent.path;
    final script = File(p.join(work.path, 'update.sh'));
    await script.writeAsString(
      buildLinuxUpdateScript(
        processId: processId,
        sourceDir: prepared,
        targetDir: target,
        executable: executable,
      ),
    );
    return script;
  }

  Future<bool> desktopUpdateCanWrite() async {
    if (Platform.isAndroid) return true;
    final executable = Platform.resolvedExecutable;
    final target = Platform.isMacOS
        ? File(executable).parent.parent.parent.parent.path
        : File(executable).parent.path;
    return _canWrite(target);
  }

  Future<void> installPreparedUpdate() async {
    final prepared = preparedPath;
    if (prepared == null || stage != UpdateStage.ready) {
      throw StateError('update is not ready');
    }
    stage = UpdateStage.installing;
    error = null;
    errorKey = null;
    notifyListeners();
    try {
      if (Platform.isAndroid) {
        final access = await AndroidBridge.instance.permissionsStatus();
        if (!access.install) {
          await AndroidBridge.instance.openInstallSettings();
          errorKey = 'androidInstallPermission';
          throw StateError('Android must allow SMPico to install apps');
        }
        final result = await AndroidBridge.instance.installApk(prepared);
        if (result['success'] != true) {
          throw StateError('${result['message'] ?? 'Install failed'}');
        }
        stage = UpdateStage.idle;
        notifyListeners();
        return;
      }

      if (!await desktopUpdateCanWrite()) {
        errorKey = 'installFolderNotWritable';
        throw StateError('installation folder is not writable');
      }
      final script = await _writeUpdateScript();
      if (Platform.isWindows) {
        await Process.start('powershell.exe', [
          '-NoProfile',
          '-ExecutionPolicy',
          'Bypass',
          '-File',
          script.path,
        ], mode: ProcessStartMode.detached);
      } else {
        await Process.start('/bin/sh', [
          script.path,
        ], mode: ProcessStartMode.detached);
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      exit(0);
    } catch (e) {
      error = '$e';
      stage = UpdateStage.error;
      notifyListeners();
    }
  }
}
