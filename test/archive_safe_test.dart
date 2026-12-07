import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:smpico/core/archive_safe.dart';

void main() {
  final root = p.join(Directory.systemTemp.path, 'smpico-archive-root');

  test('archiveTarget keeps normal entries inside the root', () {
    expect(
      archiveTarget(root, 'covers/game.jpg'),
      p.normalize(p.join(root, 'covers', 'game.jpg')),
    );
  });

  test('archiveTarget rejects traversal and absolute paths', () {
    final absolute = Platform.isWindows ? r'C:\evil.txt' : '/evil.txt';
    expect(() => archiveTarget(root, '../evil.txt'), throwsStateError);
    expect(() => archiveTarget(root, absolute), throwsStateError);
  });
}
