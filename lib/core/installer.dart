import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'adb.dart';
import 'android_bridge.dart';
import 'axml.dart';
import 'devices.dart';
import 'downloads.dart';
import 'log.dart';
import 'paths.dart';
import 'tools.dart';
import '../i18n.dart';
import '../settings.dart';

enum InstallMethod { auto, direct, overport, repack }

bool isSignatureConflict(String installResult) {
  final s = installResult.toUpperCase();
  return s.contains('INSTALL_FAILED_UPDATE_INCOMPATIBLE') ||
      s.contains('INSTALL_FAILED_INVALID_SIGNATURE') ||
      s.contains('INSTALL_PARSE_FAILED_INCONSISTENT_CERTIFICATES');
}

bool isPackageManagerCrash(String installResult) {
  final s = installResult.toLowerCase();
  return s.contains('failure calling service package: broken pipe') ||
      s.contains("can't find service: package");
}

class InstallOptions {
  InstallMethod method;
  String packageSuffix;
  bool newKey;
  bool keepSdkMeta;
  bool storeInstaller;
  String? cacheFolder; // local folder with obb/data to push
  bool downloadOnly;

  InstallOptions({
    this.method = InstallMethod.auto,
    this.packageSuffix = '',
    this.newKey = false,
    this.keepSdkMeta = false,
    this.storeInstaller = false,
    this.cacheFolder,
    this.downloadOnly = false,
  });

  InstallOptions copy() => InstallOptions(
    method: method,
    packageSuffix: packageSuffix,
    newKey: newKey,
    keepSdkMeta: keepSdkMeta,
    storeInstaller: storeInstaller,
    cacheFolder: cacheFolder,
    downloadOnly: downloadOnly,
  );
}

enum JobState { waiting, running, done, failed, cancelled }

class InstallJob extends ChangeNotifier {
  final String sourcePath;
  final String displayName;
  InstallOptions options;
  JobState state = JobState.waiting;
  String stage = '';
  final List<String> log = [];
  double progress = 0;
  String? error;
  bool cancelled = false;

  // filled by analysis
  DownloadJob? fromDownload;
  ApkInfo? apkInfo;
  bool isOvrport = false;
  String? resolvedApk; // final apk path to install
  String? cacheSrc;
  String? cacheDest; // Android/obb or Android/data

  InstallJob(this.sourcePath, this.displayName, this.options);

  void addLog(String s) {
    log.add(s);
    dlog('install $displayName: $s');
    notifyListeners();
  }

  void setStage(String s, [double? prog]) {
    stage = s;
    if (prog != null) progress = prog;
    notifyListeners();
  }
}

class Installer extends ChangeNotifier {
  Installer._();
  static final Installer instance = Installer._();

  final List<InstallJob> jobs = [];
  bool _processing = false;

  InstallJob enqueue(
    String sourcePath,
    String displayName,
    InstallOptions opts, {
    DownloadJob? fromDownload,
  }) {
    if (runningOnHeadset) {
      opts.method = InstallMethod.direct;
      opts.packageSuffix = '';
      opts.newKey = false;
      opts.storeInstaller = false;
    }
    dlog('install queued: $displayName ($sourcePath, ${opts.method.name})');
    final job = InstallJob(sourcePath, displayName, opts)
      ..fromDownload = fromDownload;
    if (fromDownload != null) {
      job.addLog('downloaded: ${fromDownload.outPath ?? ''}');
    }
    jobs.insert(0, job);
    notifyListeners();
    _process();
    return job;
  }

  void cancel(InstallJob job) {
    job.cancelled = true;
    job.state = JobState.cancelled;
    job.notifyListeners();
    notifyListeners();
  }

  Future<void> _process() async {
    if (_processing) return;
    _processing = true;
    try {
      for (;;) {
        InstallJob? next;
        for (final job in jobs) {
          if (job.state == JobState.waiting) {
            next = job;
            break;
          }
        }
        if (next == null) break;
        await _install(next);
      }
    } finally {
      _processing = false;
    }
  }

  bool _checkCancelled(InstallJob j) {
    if (j.cancelled) {
      j.state = JobState.cancelled;
      j.setStage('Cancelled');
      return true;
    }
    return false;
  }

  Future<void> _install(InstallJob job) async {
    job.state = JobState.running;
    job.setStage('Preparing…', 0);
    job.notifyListeners();
    try {
      var src = job.sourcePath;
      var cacheDir = job.options.cacheFolder;

      // ---- extract if archive ----
      if (await FileSystemEntity.isDirectory(src)) {
        final dir = Directory(src);
        final entries = await dir.list().toList();
        String? apk;
        for (final e in entries) {
          if (e is File && e.path.toLowerCase().endsWith('.apk')) apk = e.path;
          if (e is Directory && cacheDir == null) {
            final n = p.basename(e.path);
            if (n == 'obb' || n.startsWith('obb')) {
              cacheDir = e.path;
              job.cacheDest = 'Android/obb';
            } else if (n == 'data') {
              cacheDir = e.path;
              job.cacheDest = 'Android/data';
            } else if (n == 'Android') {
              final obb = Directory(p.join(e.path, 'obb'));
              final data = Directory(p.join(e.path, 'data'));
              if (await obb.exists()) {
                cacheDir = obb.path;
                job.cacheDest = 'Android/obb';
              } else if (await data.exists()) {
                cacheDir = data.path;
                job.cacheDest = 'Android/data';
              }
            }
          }
        }
        if (apk == null) {
          for (final e in entries.whereType<Directory>()) {
            await for (final f in e.list(recursive: true)) {
              if (f is File && f.path.toLowerCase().endsWith('.apk')) {
                apk = f.path;
                break;
              }
            }
            if (apk != null) break;
          }
        }
        if (apk == null) throw StateError('Apk not found: $src');
        src = apk;
      } else if (!src.toLowerCase().endsWith('.apk')) {
        job.setStage('Extracting archive', .05);
        job.addLog('extract: $src');
        final outDir = await Downloads.instance.unpack(
          src,
          onProgress: (v) {
            job.setStage(
              '${t.extractingArchive} ${(v * 100).round()}%',
              .05 + v * .1,
            );
          },
        );
        if (outDir == null) throw StateError('Unpack error: $src');
        job.addLog('unpacked to ${outDir.path}');
        // look for apk + obb/data inside
        String? apk;
        await for (final e in outDir.list(recursive: true)) {
          if (e is File && e.path.toLowerCase().endsWith('.apk')) {
            apk ??= e.path;
          } else if (e is Directory) {
            final n = p.basename(e.path).toLowerCase();
            if (n == 'obb' && cacheDir == null) {
              cacheDir = e.path;
              job.cacheDest = 'Android/obb';
            } else if (n == 'data' && cacheDir == null) {
              cacheDir = e.path;
              job.cacheDest = 'Android/data';
            }
          }
        }
        if (apk == null) throw StateError('Apk not found: $src');
        src = apk;
      }

      if (_checkCancelled(job)) return;

      // ---- analyze ----
      job.setStage('Analysing APK', .15);
      job.apkInfo = parseApk(File(src));
      job.addLog(
        'package: ${job.apkInfo!.package} '
        'v${job.apkInfo!.versionName} (${job.apkInfo!.versionCode})',
      );
      job.isOvrport = await _detectOvrport(File(src));
      job.addLog('ovrport: ${job.isOvrport}');

      // ---- pick method ----
      var method = job.options.method;
      if (runningOnHeadset) {
        method = InstallMethod.direct;
      } else if (method == InstallMethod.auto) {
        final info = Devices.instance.info;
        if (info != null && (info.matrixCracked || info.isPhoenixOvs)) {
          method = InstallMethod.direct; // clean install
        } else if (job.isOvrport) {
          method = InstallMethod.direct;
        } else {
          method = InstallMethod.repack;
        }
        job.addLog('auto -> $method');
      }

      // ---- required tools check ----
      final missing = <String>[];
      if (!runningOnHeadset && method == InstallMethod.repack) {
        if (await Tools.instance.java() == null) missing.add('java');
        if (await Tools.instance.apktoolJar() == null) {
          missing.add('apktool_2.12.1.jar');
        }
        if (await Tools.instance.apksignerJar() == null) {
          missing.add('apksigner.jar');
        }
      } else if (method == InstallMethod.overport || job.options.newKey) {
        if (await Tools.instance.java() == null) missing.add('java');
        if (await Tools.instance.apksignerJar() == null) {
          missing.add('apksigner.jar');
        }
      }
      if (missing.isNotEmpty) {
        throw StateError(
          t.missingToolsInstallationCannotContinuePutThem(
            arg1: missing.join(', '),
          ),
        );
      }

      // ---- wait for device ----
      if (Devices.instance.info == null) {
        job.setStage('Waiting for the headset');
        while (Devices.instance.info == null && !job.cancelled) {
          await Future.delayed(const Duration(seconds: 2));
        }
        if (_checkCancelled(job)) return;
      }

      var packageName = job.apkInfo?.package ?? '';
      if (method == InstallMethod.repack &&
          job.options.packageSuffix.isNotEmpty &&
          packageName.isNotEmpty) {
        packageName = '$packageName.${job.options.packageSuffix}';
      }
      var alreadyInstalled = false;
      if (packageName.isNotEmpty) {
        try {
          alreadyInstalled =
              await Adb.instance.packageApkPath(packageName) != null;
        } catch (_) {}
      }
      if (Devices.instance.info?.matrixAndroid10InstallBug == true &&
          !alreadyInstalled) {
        throw StateError(t.matrixAndroid10BlocksNewInstalls);
      }

      var apkToInstall = src;

      // ---- repack ----
      if (method == InstallMethod.repack) {
        apkToInstall = await _repack(job, src);
      } else if (method == InstallMethod.overport || job.options.newKey) {
        apkToInstall = await _sign(job, src);
      }

      if (_checkCancelled(job)) return;

      // ---- install ----
      job.setStage('Installing on headset', .75);
      if (runningOnHeadset) {
        final access = await AndroidBridge.instance.permissionsStatus();
        if (!access.install) {
          await AndroidBridge.instance.openInstallSettings();
          throw StateError(t.androidInstallPermissionNeeded);
        }
      }
      var res = await Adb.instance.installOnDevice(
        apkToInstall,
        installer: job.options.storeInstaller ? 'com.picovr.store' : null,
        grantAll: true,
      );
      job.addLog(res);
      final installedPackage = packageName;
      if (!res.contains('Success') &&
          isSignatureConflict(res) &&
          installedPackage.isNotEmpty) {
        job.addLog(
          'signature mismatch with the installed copy, removing it and retrying',
        );
        final un = await Adb.instance.uninstall(installedPackage);
        job.addLog('uninstall: ${un.trim()}');
        job.setStage('Installing on headset', .8);
        res = await Adb.instance.installOnDevice(
          apkToInstall,
          installer: job.options.storeInstaller ? 'com.picovr.store' : null,
          grantAll: true,
        );
        job.addLog(res);
      }
      if (!res.contains('Success')) {
        if (isPackageManagerCrash(res) &&
            Devices.instance.info?.matrixAndroid10InstallBug == true) {
          throw StateError(t.matrixAndroid10BlocksNewInstalls);
        }
        throw StateError('Install error: $res');
      }

      // ---- cache ----
      if (cacheDir != null) {
        job.setStage('Copying game cache', .85);
        if (runningOnHeadset) {
          final dest = job.cacheDest ?? 'Android/obb';
          if (!await AndroidBridge.instance.canWritePath('/sdcard/$dest')) {
            if (dest == 'Android/data') {
              throw StateError(t.androidDataCacheUnavailable);
            }
            await AndroidBridge.instance.openStorageSettings();
            throw StateError(t.androidStoragePermissionNeeded);
          }
        }
        if (!await _pushCache(job, cacheDir)) return; // cancelled
      }

      job.state = JobState.done;
      job.setStage('Install complete', 1);
      await _recordHistory(job);
      await _cleanupDownload(job);
    } catch (e) {
      job.state = JobState.failed;
      job.error = '$e';
      job.setStage('Install error');
      job.addLog('error: $e');
    }
    notifyListeners();
  }

  /// Drop the source archive and its unpacked folder once the game is on
  /// the headset, but only when they live in our downloads dir — files the
  /// user picked from elsewhere stay untouched.
  Future<void> _cleanupDownload(InstallJob job) async {
    if (job.options.downloadOnly) return;
    if (!Settings.instance.get<bool>('delete_after_install', true)) return;
    try {
      final dl = (await AppPaths.downloads()).path;
      final src = job.sourcePath;
      if (!p.isWithin(dl, src)) return;
      final type = await FileSystemEntity.type(src);
      if (type == FileSystemEntityType.file) {
        await File(src).delete();
        final base = p
            .basenameWithoutExtension(src)
            .replaceAll(RegExp(r'\.\d+$'), '');
        final unpacked = Directory(p.join(p.dirname(src), base));
        // base can be empty for names like ".2.zip" — never delete a dir
        // that isn't strictly inside the downloads folder
        if (base.isNotEmpty &&
            await unpacked.exists() &&
            p.isWithin(dl, unpacked.path)) {
          await unpacked.delete(recursive: true);
        }
      } else if (type == FileSystemEntityType.directory) {
        await Directory(src).delete(recursive: true);
      }
      job.addLog('removed downloaded files');
    } catch (e) {
      dlog('delete-after-install failed: $e');
    }
  }

  Future<bool> _detectOvrport(File apk) async {
    // OVRPORT_HOT_WORDS = ovrport, libopenxr_loader_meta, _yvr — they show
    // up in zip entry names (libs, config blobs) in the central directory.
    try {
      final names = apkEntryNames(apk).join('\n').toLowerCase();
      return names.contains('ovrport') ||
          names.contains('overport') ||
          names.contains('libopenxr_loader_meta') ||
          names.contains('_yvr');
    } catch (_) {
      return false;
    }
  }

  /// apktool d -> rename package + suffix -> strip metadata -> b -> sign
  Future<String> _repack(InstallJob job, String apk) async {
    final java = await Tools.instance.java();
    final apktool = await Tools.instance.apktoolJar();
    if (java == null || apktool == null) {
      throw StateError('apktool/java not found');
    }
    final work = await AppPaths.compileDir();
    await work.create(recursive: true);
    final base = p.basenameWithoutExtension(apk);
    final decDir = Directory(p.join(work.path, '${base}_dec'));
    if (await decDir.exists()) await decDir.delete(recursive: true);

    job.setStage('Repacking', .3);
    job.addLog('apktool d $apk');
    var r = await Process.run(java, [
      '-jar',
      apktool.path,
      'd',
      '-f',
      '-o',
      decDir.path,
      apk,
    ], workingDirectory: work.path);
    job.addLog('${r.stdout}\n${r.stderr}'.trim());
    if (r.exitCode != 0) throw StateError('apktool d failed');

    // rename package (+suffix)
    var pkg = job.apkInfo?.package ?? '';
    var newPkg = pkg;
    if (job.options.packageSuffix.isNotEmpty && pkg.isNotEmpty) {
      newPkg = '$pkg.${job.options.packageSuffix}';
    }
    if (newPkg != pkg && pkg.isNotEmpty) {
      job.addLog('rename package: $pkg -> $newPkg');
      final manifest = File(p.join(decDir.path, 'AndroidManifest.xml'));
      if (await manifest.exists()) {
        var m = await manifest.readAsString();
        m = m.replaceAll('package="$pkg"', 'package="$newPkg"');
        // provider/fileprovider authorities
        m = m.replaceAll('"$pkg.', '"$newPkg.');
        await manifest.writeAsString(m);
      }
      // apktool.yml package rename tag
      final yml = File(p.join(decDir.path, 'apktool.yml'));
      if (await yml.exists()) {
        var y = await yml.readAsString();
        y = y.replaceAll(pkg, newPkg);
        await yml.writeAsString(y);
      }
    }

    // strip SDK metadata (pvr.sdk.version etc.) unless kept
    if (!job.options.keepSdkMeta) {
      final manifest = File(p.join(decDir.path, 'AndroidManifest.xml'));
      if (await manifest.exists()) {
        var m = await manifest.readAsString();
        m = m.replaceAll(
          RegExp(
            r'\s*<meta-data[^>]*(?:sdk|pvr)[^>]*/>\s*',
            caseSensitive: false,
          ),
          '\n',
        );
        await manifest.writeAsString(m);
        job.addLog('sdk metadata stripped');
      }
    }

    job.setStage('Repacking', .5);
    final outApk = p.join(work.path, '${base}_repack.apk');
    job.addLog('apktool b');
    r = await Process.run(java, [
      '-jar',
      apktool.path,
      'b',
      '-o',
      outApk,
      decDir.path,
    ], workingDirectory: work.path);
    job.addLog('${r.stdout}\n${r.stderr}'.trim());
    if (r.exitCode != 0) throw StateError('apktool b failed');
    return _sign(job, outApk);
  }

  /// Sign an APK with apksigner + a generated keystore.
  Future<String> _sign(InstallJob job, String apk) async {
    final java = await Tools.instance.java();
    final signer = await Tools.instance.apksignerJar();
    if (java == null || signer == null) {
      throw StateError('apksigner/java not found');
    }
    final ks = await _ensureKeystore();
    job.setStage('Signing', .62);
    final signed = p.setExtension(apk, '.signed.apk');
    final r = await Process.run(java, [
      '-jar',
      signer.path,
      'sign',
      '--ks',
      ks.path,
      '--ks-pass',
      'pass:smpico',
      '--key-pass',
      'pass:smpico',
      '--out',
      signed,
      apk,
    ]);
    job.addLog('sign: ${r.stdout}${r.stderr}'.trim());
    if (r.exitCode != 0) throw StateError('signing failed');
    return signed;
  }

  Future<File> _ensureKeystore() async {
    final dir = await AppPaths.keysDir();
    await dir.create(recursive: true);
    final ks = File(p.join(dir.path, 'smpico.keystore'));
    if (await ks.exists()) return ks;
    final keytool =
        await Tools.instance.keytool() ??
        await Tools.instance.java().then(
          (j) => j == null ? null : p.join(p.dirname(j), 'keytool'),
        );
    if (keytool == null) throw StateError('keytool not found');
    await Process.run(keytool, [
      '-genkeypair',
      '-v',
      '-keystore',
      ks.path,
      '-alias',
      'smpico',
      '-keyalg',
      'RSA',
      '-keysize',
      '2048',
      '-validity',
      '10000',
      '-storepass',
      'smpico',
      '-keypass',
      'smpico',
      '-dname',
      'CN=SMPico',
    ]);
    return ks;
  }

  /// Push the unpacked obb/data folders. Returns false when the job was
  /// cancelled midway; throws when adb fails, so a half-copied cache never
  /// counts as a finished install (and never triggers download cleanup).
  Future<bool> _pushCache(InstallJob job, String cacheDir) async {
    final dir = Directory(cacheDir);
    if (!await dir.exists()) return true;
    final dest = job.cacheDest ?? 'Android/obb';
    await for (final e in dir.list()) {
      if (_checkCancelled(job)) return false;
      final name = p.basename(e.path);
      if (e is Directory) {
        job.addLog('push $name -> /sdcard/$dest/$name');
        final r = await Adb.instance.push(e.path, '/sdcard/$dest/$name');
        job.addLog('${r.stdout} ${r.stderr}'.trim());
        if (r.exitCode != 0) {
          throw StateError(
            'cache copy failed for $name (adb exit ${r.exitCode})',
          );
        }
      }
    }
    if (_checkCancelled(job)) return false;
    job.addLog('cache done');
    return true;
  }

  Future<void> _recordHistory(InstallJob job) async {
    try {
      final f = await AppPaths.historyFile();
      List<dynamic> hist = [];
      if (await f.exists()) {
        hist = jsonDecode(await f.readAsString());
      }
      hist.insert(0, {
        'name': job.apkInfo?.label.isNotEmpty == true
            ? job.apkInfo!.label
            : job.displayName,
        'package': job.apkInfo?.package ?? '',
        'version': job.apkInfo?.versionName ?? '',
        'source': job.sourcePath,
        'method': job.options.method.name,
        'at': DateTime.now().toIso8601String(),
      });
      await f.writeAsString(jsonEncode(hist));
    } catch (_) {}
  }
}
