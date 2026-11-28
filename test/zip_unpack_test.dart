import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:smpico/core/downloads.dart';

void main() {
  late Directory tmp;

  setUp(() async => tmp = await Directory.systemTemp.createTemp('smpico_zip'));
  tearDown(() async => tmp.delete(recursive: true));

  Future<String> zip(String name, Map<String, String> entries) async {
    final ar = Archive();
    entries.forEach((n, c) => ar.add(ArchiveFile.bytes(n, c.codeUnits)));
    final path = p.join(tmp.path, 'dl', name);
    await File(path).create(recursive: true);
    await File(path).writeAsBytes(ZipEncoder().encode(ar));
    return path;
  }

  test('normal archive unpacks', () async {
    final path = await zip('game.zip', {'game/app.apk': 'x'});
    final out = await Downloads.instance.unpack(path);
    expect(File(p.join(out!.path, 'game', 'app.apk')).existsSync(), isTrue);
  });

  test('entries escaping the output dir are refused', () async {
    final path = await zip('evil.zip', {'../../escaped.txt': 'pwned'});
    await expectLater(Downloads.instance.unpack(path), throwsStateError);
    expect(File(p.join(tmp.path, 'escaped.txt')).existsSync(), isFalse);
  });
}
