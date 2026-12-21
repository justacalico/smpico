import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' as zip;
import 'package:flutter_test/flutter_test.dart';
import 'package:koni_archive/koni_archive.dart';
import 'package:path/path.dart' as p;
import 'package:smpico/core/archive_extract.dart';

void main() {
  late Directory tmp;

  setUp(() async => tmp = await Directory.systemTemp.createTemp('smpico_arch'));
  tearDown(() async => tmp.delete(recursive: true));

  test('7z archive unpacks with the Dart extractor', () async {
    final sink = BytesBuilderSink();
    final writer = Archive.create(sink, format: const SevenZWriteFormat());
    await writer.addEntry(
      ArchiveEntrySpec(path: 'game', type: ArchiveEntryType.directory),
    );
    await writer.addBytes(
      ArchiveEntrySpec(path: 'game/app.apk'),
      Uint8List.fromList('apk'.codeUnits),
    );
    await writer.addBytes(
      ArchiveEntrySpec(path: 'game/obb/data.bin'),
      Uint8List.fromList('obb'.codeUnits),
    );
    await writer.close();
    await sink.close();

    final path = p.join(tmp.path, 'game.7z');
    await File(path).writeAsBytes(sink.takeBytes());
    final out = p.join(tmp.path, 'out');
    await extractArchiveWithDart(path, out);

    expect(File(p.join(out, 'game', 'app.apk')).readAsStringSync(), 'apk');
    expect(
      File(p.join(out, 'game', 'obb', 'data.bin')).readAsStringSync(),
      'obb',
    );
  });

  test('split zip volumes unpack as one archive', () async {
    final ar = zip.Archive();
    ar.add(zip.ArchiveFile.bytes('game/app.apk', 'apk-data'.codeUnits));
    final bytes = zip.ZipEncoder().encode(ar);
    final stem = p.join(tmp.path, 'game.zip');
    final first = File('$stem.001');
    final second = File('$stem.002');
    final splitAt = bytes.length ~/ 2;
    await first.writeAsBytes(bytes.sublist(0, splitAt));
    await second.writeAsBytes(bytes.sublist(splitAt));

    final out = p.join(tmp.path, 'out');
    await extractArchiveWithDart(first.path, out);

    expect(File(p.join(out, 'game', 'app.apk')).readAsStringSync(), 'apk-data');
  });

  test('rar volume names follow both naming schemes', () {
    expect(rarVolumePath('/x/game.part1.rar', 3), '/x/game.part3.rar');
    expect(rarVolumePath('/x/game.part01.rar', 3), '/x/game.part03.rar');
    expect(rarVolumePath('/x/game.rar', 2), '/x/game.r00');
    expect(rarVolumePath('/x/game.rar', 4), '/x/game.r02');
  });
}
