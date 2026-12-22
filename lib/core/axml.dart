import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'log.dart';

/// Minimal binary AndroidManifest.xml reader — extracts package,
/// versionCode/versionName and label without a full apktool decode.
/// Same thing the original does via androguard.
class ApkInfo {
  String package = '';
  String versionName = '';
  int versionCode = 0;
  String label = '';
  int labelRes = 0;
  int minSdk = 0;
  int targetSdk = 0;
  List<String> permissions = [];
}

/// All entry names in the apk's central directory — cheap, no extraction.
List<String> apkEntryNames(File apk) {
  final raf = apk.openSync();
  try {
    final size = raf.lengthSync();
    final tail = size > 66000 ? 66000 : size;
    raf.setPositionSync(size - tail);
    final buf = raf.readSync(tail);
    var eocd = -1;
    for (var i = tail - 22; i >= 0; i--) {
      if (buf[i] == 0x50 &&
          buf[i + 1] == 0x4b &&
          buf[i + 2] == 5 &&
          buf[i + 3] == 6) {
        eocd = i;
        break;
      }
    }
    if (eocd < 0) return const [];
    final bd = ByteData.sublistView(buf);
    final count = bd.getUint16(eocd + 10, Endian.little);
    var off = bd.getUint32(eocd + 16, Endian.little);
    final names = <String>[];
    for (var i = 0; i < count; i++) {
      raf.setPositionSync(off);
      final h = raf.readSync(46);
      final hd = ByteData.sublistView(h);
      if (hd.getUint32(0, Endian.little) != 0x02014b50) break;
      final nlen = hd.getUint16(28, Endian.little);
      final elen = hd.getUint16(30, Endian.little);
      final clen = hd.getUint16(32, Endian.little);
      names.add(utf8.decode(raf.readSync(nlen)));
      off += 46 + nlen + elen + clen;
    }
    return names;
  } catch (e) {
    dlog('apkEntryNames ${apk.path}: $e');
    return const [];
  } finally {
    raf.closeSync();
  }
}

Uint8List _apkEntry(File apk, String name) {
  // minimal ZIP reader: scan end-of-central-directory, walk entries
  final raf = apk.openSync();
  try {
    final size = raf.lengthSync();
    final tail = size > 66000 ? 66000 : size;
    raf.setPositionSync(size - tail);
    final buf = raf.readSync(tail);
    var eocd = -1;
    for (var i = tail - 22; i >= 0; i--) {
      if (buf[i] == 0x50 &&
          buf[i + 1] == 0x4b &&
          buf[i + 2] == 5 &&
          buf[i + 3] == 6) {
        eocd = i;
        break;
      }
    }
    if (eocd < 0) throw StateError('bad zip');
    final bd = ByteData.sublistView(buf);
    final count = bd.getUint16(eocd + 10, Endian.little);
    var off = bd.getUint32(eocd + 16, Endian.little);
    for (var i = 0; i < count; i++) {
      raf.setPositionSync(off);
      final h = raf.readSync(46);
      final hd = ByteData.sublistView(h);
      if (hd.getUint32(0, Endian.little) != 0x02014b50) break;
      final method = hd.getUint16(10, Endian.little);
      final csize = hd.getUint32(20, Endian.little);
      final nlen = hd.getUint16(28, Endian.little);
      final elen = hd.getUint16(30, Endian.little);
      final nameBytes = raf.readSync(nlen);
      final fname = utf8.decode(nameBytes);
      final clen = hd.getUint16(32, Endian.little);
      final localOff = hd.getUint32(42, Endian.little);
      off += 46 + nlen + elen + clen;
      if (fname != name) continue;
      raf.setPositionSync(localOff);
      final lh = raf.readSync(30);
      final lhd = ByteData.sublistView(lh);
      final lnlen = lhd.getUint16(26, Endian.little);
      final lelen = lhd.getUint16(28, Endian.little);
      raf.setPositionSync(localOff + 30 + lnlen + lelen);
      final data = raf.readSync(csize);
      if (method == 0) return data;
      if (method == 8) {
        return Uint8List.fromList(ZLibDecoder().decodeBytes(data, raw: true));
      }
      throw StateError('unsupported zip method $method');
    }
    throw StateError('$name not in apk');
  } finally {
    raf.closeSync();
  }
}

ApkInfo parseApk(File apk) {
  final info = ApkInfo();
  try {
    final axml = _apkEntry(apk, 'AndroidManifest.xml');
    _parseManifest(axml, info);
  } catch (e) {
    dlog('parseApk ${apk.path}: $e');
  }
  return info;
}

List<String> _readStringPool(Uint8List data, int chunkStart, int headerSize) {
  final d = ByteData.sublistView(data);
  if (headerSize < 28 || chunkStart + headerSize > data.length) return [];
  final count = d.getUint32(chunkStart + 8, Endian.little);
  final flags = d.getUint32(chunkStart + 16, Endian.little);
  final stringsStart = d.getUint32(chunkStart + 20, Endian.little);
  final isUtf8 = (flags & 0x100) != 0;
  final offsetsAt = chunkStart + headerSize;
  final stringsBase = chunkStart + stringsStart;
  final strings = <String>[];
  for (var i = 0; i < count; i++) {
    try {
      final offset = d.getUint32(offsetsAt + i * 4, Endian.little);
      var q = stringsBase + offset;
      if (q < 0 || q >= data.length) {
        strings.add('');
        continue;
      }
      if (isUtf8) {
        var u16len = data[q++];
        if ((u16len & 0x80) != 0) {
          u16len = ((u16len & 0x7f) << 8) | data[q++];
        }
        var byteLen = data[q++];
        if ((byteLen & 0x80) != 0) {
          byteLen = ((byteLen & 0x7f) << 8) | data[q++];
        }
        strings.add(
          utf8.decode(data.sublist(q, q + byteLen), allowMalformed: true),
        );
      } else {
        var len = data[q] | (data[q + 1] << 8);
        q += 2;
        if ((len & 0x8000) != 0) {
          len = ((len & 0x7fff) << 16) | (data[q] | (data[q + 1] << 8));
          q += 2;
        }
        final u16 = Uint16List(len);
        for (var n = 0; n < len; n++) {
          u16[n] = data[q + n * 2] | (data[q + n * 2 + 1] << 8);
        }
        strings.add(String.fromCharCodes(u16));
      }
    } catch (_) {
      strings.add('');
    }
  }
  return strings;
}

void _parseManifest(Uint8List data, ApkInfo info) {
  if (data.length < 8) return;
  final d = ByteData.sublistView(data);
  if (d.getUint32(0, Endian.little) != 0x00080003) return;
  var strings = <String>[];
  var p = 8;

  String stringAt(int index) =>
      index >= 0 && index < strings.length ? strings[index] : '';

  while (p + 8 <= data.length) {
    final chunkStart = p;
    final type = d.getUint16(p, Endian.little);
    final headerSize = d.getUint16(p + 2, Endian.little);
    final chunkSize = d.getUint32(p + 4, Endian.little);
    if (chunkSize < 8 || chunkStart + chunkSize > data.length) break;

    if (type == 0x0001) {
      strings = _readStringPool(data, chunkStart, headerSize);
    } else if (type == 0x0102 && chunkSize >= 36) {
      final name = stringAt(d.getUint32(chunkStart + 20, Endian.little));
      final attributeStart = d.getUint16(chunkStart + 24, Endian.little);
      final attributeSize = d.getUint16(chunkStart + 26, Endian.little);
      final attributeCount = d.getUint16(chunkStart + 28, Endian.little);
      final attrs = <String, (String, int)>{};
      var ap = chunkStart + 16 + attributeStart;
      for (var i = 0; i < attributeCount; i++) {
        if (ap + 20 > chunkStart + chunkSize || attributeSize < 20) break;
        final attrName = stringAt(d.getUint32(ap + 4, Endian.little));
        final rawValue = d.getUint32(ap + 8, Endian.little);
        final dataType = data[ap + 15];
        final value = d.getUint32(ap + 16, Endian.little);
        var stringValue = '';
        if (dataType == 3) {
          final index = rawValue != 0xffffffff ? rawValue : value;
          stringValue = stringAt(index);
        }
        attrs[attrName] = (stringValue, value);
        ap += attributeSize;
      }

      if (name == 'manifest') {
        info.package = attrs['package']?.$1 ?? '';
        info.versionName = attrs['versionName']?.$1 ?? '';
        info.versionCode = attrs['versionCode']?.$2 ?? 0;
      } else if (name == 'application') {
        final label = attrs['label'];
        if (label != null) {
          if (label.$1.isNotEmpty) info.label = label.$1;
          info.labelRes = label.$2;
        }
      } else if (name == 'uses-sdk') {
        info.minSdk = attrs['minSdkVersion']?.$2 ?? 0;
        info.targetSdk = attrs['targetSdkVersion']?.$2 ?? 0;
      } else if (name == 'uses-permission') {
        final permission = attrs['name']?.$1 ?? '';
        if (permission.isNotEmpty) info.permissions.add(permission);
      }
    }
    p = chunkStart + chunkSize;
  }
}
