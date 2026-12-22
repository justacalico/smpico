import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smpico/core/axml.dart';
import 'package:smpico/core/installer.dart';

Uint8List _stringPool(List<String> values) {
  final encoded = values.map(utf8.encode).toList();
  final offsets = <int>[];
  var dataSize = 0;
  for (final bytes in encoded) {
    offsets.add(dataSize);
    dataSize += bytes.length + 3;
  }
  final stringsStart = 28 + values.length * 4;
  var size = stringsStart + dataSize;
  size += (4 - size % 4) % 4;
  final out = Uint8List(size);
  final d = ByteData.sublistView(out);
  d.setUint16(0, 0x0001, Endian.little);
  d.setUint16(2, 28, Endian.little);
  d.setUint32(4, size, Endian.little);
  d.setUint32(8, values.length, Endian.little);
  d.setUint32(12, 0, Endian.little);
  d.setUint32(16, 0x100, Endian.little);
  d.setUint32(20, stringsStart, Endian.little);
  d.setUint32(24, 0, Endian.little);
  var q = stringsStart;
  for (var i = 0; i < values.length; i++) {
    d.setUint32(28 + i * 4, offsets[i], Endian.little);
    final bytes = encoded[i];
    out[q++] = values[i].length;
    out[q++] = bytes.length;
    out.setRange(q, q + bytes.length, bytes);
    q += bytes.length + 1;
  }
  return out;
}

Uint8List _startElement(int nameIndex, List<(int, int, int, int)> attrs) {
  final size = 36 + attrs.length * 20;
  final out = Uint8List(size);
  final d = ByteData.sublistView(out);
  d.setUint16(0, 0x0102, Endian.little);
  d.setUint16(2, 16, Endian.little);
  d.setUint32(4, size, Endian.little);
  d.setUint32(8, 0, Endian.little);
  d.setUint32(12, 0, Endian.little);
  d.setUint32(16, 0xffffffff, Endian.little);
  d.setUint32(20, nameIndex, Endian.little);
  d.setUint16(24, 20, Endian.little);
  d.setUint16(26, 20, Endian.little);
  d.setUint16(28, attrs.length, Endian.little);
  var p = 36;
  for (final attr in attrs) {
    d.setUint32(p, 0xffffffff, Endian.little);
    d.setUint32(p + 4, attr.$1, Endian.little);
    d.setUint32(p + 8, attr.$2, Endian.little);
    d.setUint16(p + 12, 8, Endian.little);
    out[p + 14] = 0;
    out[p + 15] = attr.$3;
    d.setUint32(p + 16, attr.$4, Endian.little);
    p += 20;
  }
  return out;
}

Uint8List _manifestBytes() {
  const none = 0xffffffff;
  final chunks = <Uint8List>[
    _stringPool([
      'manifest',
      'package',
      'com.example.test',
      'versionName',
      '9.8',
      'versionCode',
      'application',
      'label',
      'Test App',
      'uses-sdk',
      'minSdkVersion',
      'targetSdkVersion',
      'uses-permission',
      'name',
      'android.permission.INTERNET',
    ]),
    _startElement(0, [(1, 2, 3, 2), (3, 4, 3, 4), (5, none, 0x10, 77)]),
    _startElement(6, [(7, 8, 3, 8)]),
    _startElement(9, [(10, none, 0x10, 24), (11, none, 0x10, 34)]),
    _startElement(12, [(13, 14, 3, 14)]),
  ];
  final size = 8 + chunks.fold<int>(0, (sum, chunk) => sum + chunk.length);
  final out = Uint8List(size);
  final d = ByteData.sublistView(out);
  d.setUint32(0, 0x00080003, Endian.little);
  d.setUint32(4, size, Endian.little);
  var p = 8;
  for (final chunk in chunks) {
    out.setRange(p, p + chunk.length, chunk);
    p += chunk.length;
  }
  return out;
}

void main() {
  test('parseApk reads package metadata from binary Android XML', () async {
    final manifest = _manifestBytes();
    final zip = Archive()
      ..addFile(ArchiveFile('AndroidManifest.xml', manifest.length, manifest));
    final bytes = Uint8List.fromList(ZipEncoder().encode(zip));
    final file = File(
      '${Directory.systemTemp.path}/smpico_axml_test_${DateTime.now().microsecondsSinceEpoch}.apk',
    );
    await file.writeAsBytes(bytes);
    addTearDown(() async {
      if (await file.exists()) await file.delete();
    });

    final info = parseApk(file);

    expect(info.package, 'com.example.test');
    expect(info.versionName, '9.8');
    expect(info.versionCode, 77);
    expect(info.label, 'Test App');
    expect(info.minSdk, 24);
    expect(info.targetSdk, 34);
    expect(info.permissions, ['android.permission.INTERNET']);
    expect(apkEntryNames(file), ['AndroidManifest.xml']);
  });

  test('signature install failures are detected', () {
    expect(
      isSignatureConflict('Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE]'),
      isTrue,
    );
    expect(
      isSignatureConflict('INSTALL_FAILED_INVALID_SIGNATURE: bad cert'),
      isTrue,
    );
    expect(
      isSignatureConflict('INSTALL_PARSE_FAILED_INCONSISTENT_CERTIFICATES'),
      isTrue,
    );
    expect(isSignatureConflict('INSTALL_FAILED_OLDER_SDK'), isFalse);
    expect(isSignatureConflict('Success'), isFalse);
  });
}
