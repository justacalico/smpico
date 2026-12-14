import 'dart:io';

import 'package:path/path.dart' as p;

import 'paths.dart';

/// Resolves external tools the way the original SMPico does: a bundled
/// tools/ directory first, then PATH. Windows builds ship adb.exe,
/// apktool_2.12.1.jar, apksigner.jar, SignApk.jar, UnRAR.exe, scrcpy.exe,
/// keytool.exe, openssl.exe and overportcli-1.2.2-all.jar plus a JRE in
/// tools/java/bin.
class Tools {
  Tools._();
  static final Tools instance = Tools._();

  static String get _ext => Platform.isWindows ? '.exe' : '';

  Future<List<Directory>> _dirs() async {
    final dirs = <Directory>[await AppPaths.tools()];
    final exeDir = p.dirname(Platform.resolvedExecutable);
    dirs.add(Directory(p.join(exeDir, 'tools')));
    if (Platform.isMacOS) {
      final contents = p.dirname(exeDir);
      if (p.basename(contents) == 'Contents') {
        dirs.add(Directory(p.join(contents, 'Resources', 'tools')));
      }
    }
    final seen = <String>{};
    return dirs.where((d) => seen.add(d.path)).toList();
  }

  Future<String?> _find(String name) async {
    for (final dir in await _dirs()) {
      final local = File(p.join(dir.path, name));
      if (await local.exists()) return local.path;
    }
    final found = await _which(name);
    return found;
  }

  /// When true, PATH lookups are skipped — every tool resolves missing.
  /// Tests set this so goldens are deterministic and no real adb/scrcpy
  /// ever fires, regardless of the machine's PATH.
  static bool bundledOnly = false;

  Future<String?> _which(String name) async {
    if (bundledOnly) return null;
    try {
      final cmd = Platform.isWindows ? 'where' : 'which';
      final r = await Process.run(cmd, [name]);
      if (r.exitCode == 0) {
        final first = '${r.stdout}'.split(RegExp(r'\r?\n')).first.trim();
        if (first.isNotEmpty) return first;
      }
    } catch (_) {}
    return null;
  }

  Future<String?> adb() => _find('adb$_ext');

  Future<String?> scrcpy() async {
    for (final dir in await _dirs()) {
      for (final cand in ['scrcpy$_ext', 'scrcpy/scrcpy$_ext']) {
        final f = File(p.join(dir.path, cand));
        if (await f.exists()) return f.path;
      }
    }
    return _which('scrcpy$_ext');
  }

  Future<String?> java() async {
    for (final dir in await _dirs()) {
      final bundled = File(p.join(dir.path, 'java', 'bin', 'java$_ext'));
      if (await bundled.exists()) return bundled.path;
    }
    return _which('java$_ext');
  }

  Future<String?> keytool() async {
    for (final dir in await _dirs()) {
      final bundled = File(p.join(dir.path, 'java', 'bin', 'keytool$_ext'));
      if (await bundled.exists()) return bundled.path;
    }
    return _which('keytool$_ext');
  }

  Future<String?> unrar() async {
    for (final dir in await _dirs()) {
      for (final n in ['UnRAR$_ext', 'unrar$_ext', 'unrar/UnRAR$_ext']) {
        final f = File(p.join(dir.path, n));
        if (await f.exists()) return f.path;
      }
    }
    return _which('unrar');
  }

  Future<String?> sevenZip() => _which(Platform.isWindows ? '7z.exe' : '7z');

  Future<File?> _jar(String name) async {
    for (final dir in await _dirs()) {
      for (final cand in [
        name,
        'apktool/$name',
        'signer/$name',
        'overport/$name',
      ]) {
        final f = File(p.join(dir.path, cand));
        if (await f.exists()) return f;
      }
    }
    return null;
  }

  Future<File?> apktoolJar() async {
    for (final dir in await _dirs()) {
      for (final n in const ['apktool_2.12.1.jar', 'apktool.jar']) {
        for (final cand in [n, 'apktool/$n']) {
          final f = File(p.join(dir.path, cand));
          if (await f.exists()) return f;
        }
      }
    }
    return null;
  }

  Future<File?> apksignerJar() => _jar('apksigner.jar');

  /// Names of tools that are missing, matching the original's
  /// "tools not found" check.
  Future<List<String>> missing() async {
    final out = <String>[];
    if (await adb() == null) out.add('adb$_ext');
    if (await java() == null) out.add('java$_ext');
    if (await apktoolJar() == null) out.add('apktool_2.12.1.jar');
    if (await apksignerJar() == null) out.add('apksigner.jar');
    return out;
  }
}
