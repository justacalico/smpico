import 'dart:io';
import 'dart:typed_data';

import 'package:koni_archive/io.dart';
import 'package:path/path.dart' as p;

import 'archive_safe.dart';

Future<void> extractArchiveWithDart(
  String path,
  String outDirPath, {
  void Function(double)? onProgress,
}) async {
  final volumes = splitVolumePaths(path);
  final extraVolumes = <ByteSource>[];
  final source = volumes.length > 1
      ? await SplitArchiveSource.open(volumes)
      : await FileByteSource.open(path);
  Archive archive;
  try {
    archive = await Archive.open(
      source,
      options: ArchiveReadOptions(
        nextVolume: (volume) async {
          final volumePath = rarVolumePath(path, volume);
          if (volumePath == null || !await File(volumePath).exists()) {
            return null;
          }
          final opened = await FileByteSource.open(volumePath);
          extraVolumes.add(opened);
          return opened;
        },
      ),
    );
  } catch (_) {
    await source.close();
    rethrow;
  }

  try {
    await Directory(outDirPath).create(recursive: true);
    var done = 0;
    for (final entry in archive.entries) {
      if (entry.pathEscapedRoot) {
        throw StateError('Archive entry escapes the output folder');
      }
      final target = archiveTarget(outDirPath, entry.path);
      if (entry.type == ArchiveEntryType.file) {
        await File(target).parent.create(recursive: true);
        final output = File(target).openWrite();
        try {
          await for (final chunk in archive.openRead(entry)) {
            output.add(chunk);
          }
        } finally {
          await output.close();
        }
      } else if (entry.type == ArchiveEntryType.directory) {
        await Directory(target).create(recursive: true);
      }
      done++;
      if (archive.entries.isNotEmpty) {
        onProgress?.call(done / archive.entries.length);
      }
    }
  } finally {
    await archive.close();
    for (final volume in extraVolumes) {
      await volume.close();
    }
  }
}

List<String> splitVolumePaths(String path) {
  if (!path.toLowerCase().endsWith('.001')) return [path];
  final stem = path.substring(0, path.length - 4);
  final paths = [path];
  for (var volume = 2; ; volume++) {
    final candidate = '$stem.${volume.toString().padLeft(3, '0')}';
    if (!File(candidate).existsSync()) break;
    paths.add(candidate);
  }
  return paths;
}

String? rarVolumePath(String firstPath, int volume) {
  final name = p.basename(firstPath);
  final part = RegExp(
    r'^(.*)\.part(\d+)\.rar$',
    caseSensitive: false,
  ).firstMatch(name);
  if (part != null) {
    final width = part.group(2)!.length;
    final number = volume.toString().padLeft(width, '0');
    return p.join(p.dirname(firstPath), '${part.group(1)}.part$number.rar');
  }
  if (!name.toLowerCase().endsWith('.rar')) return null;
  final stem = p.join(p.dirname(firstPath), name.substring(0, name.length - 4));
  return '$stem.r${(volume - 2).toString().padLeft(2, '0')}';
}

class SplitArchiveSource implements ByteSource {
  SplitArchiveSource._(this._files, this._lengths, this._starts, this.name);

  static Future<SplitArchiveSource> open(List<String> paths) async {
    final files = <RandomAccessFile>[];
    try {
      final lengths = <int>[];
      final starts = <int>[];
      var start = 0;
      for (final path in paths) {
        final file = await File(path).open();
        files.add(file);
        final length = await file.length();
        lengths.add(length);
        starts.add(start);
        start += length;
      }
      return SplitArchiveSource._(files, lengths, starts, paths.first);
    } catch (_) {
      for (final file in files) {
        await file.close();
      }
      rethrow;
    }
  }

  final List<RandomAccessFile> _files;
  final List<int> _lengths;
  final List<int> _starts;
  bool _closed = false;
  Future<void> _lock = Future.value();

  @override
  final String name;

  @override
  int get length {
    var total = 0;
    for (final part in _lengths) {
      total += part;
    }
    return total;
  }

  @override
  Future<Uint8List> read(int offset, int length) {
    if (offset < 0) {
      throw ArgumentError.value(offset, 'offset', 'must be non-negative');
    }
    if (length < 0) {
      throw ArgumentError.value(length, 'length', 'must be non-negative');
    }
    if (offset + length > this.length) {
      throw UnexpectedEofException(
        'read of $length byte(s) at offset $offset extends past the end of the ${this.length}-byte source',
        offset: offset,
      );
    }
    return _synchronized(() async {
      if (_closed) {
        throw ArchiveClosedException('read($offset, $length) after close()');
      }
      final result = Uint8List(length);
      var filled = 0;
      while (filled < length) {
        final absolute = offset + filled;
        var index = _starts.length - 1;
        while (index > 0 && absolute < _starts[index]) {
          index--;
        }
        final within = absolute - _starts[index];
        var count = length - filled;
        final leftInVolume = _lengths[index] - within;
        if (count > leftInVolume) count = leftInVolume;
        await _files[index].setPosition(within);
        final got = await _files[index].readInto(
          result,
          filled,
          filled + count,
        );
        if (got <= 0) {
          throw UnexpectedEofException(
            'volume ended while reading the archive',
            offset: absolute,
          );
        }
        filled += got;
      }
      return result;
    });
  }

  @override
  Future<void> close() => _synchronized(() async {
    if (_closed) return;
    _closed = true;
    for (final file in _files) {
      await file.close();
    }
  });

  Future<T> _synchronized<T>(Future<T> Function() action) {
    final result = _lock.then((_) => action());
    _lock = result.then((_) {}, onError: (Object _) {});
    return result;
  }
}
